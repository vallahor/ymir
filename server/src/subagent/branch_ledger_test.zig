const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const store = @import("../store/store.zig");
const clock_module = @import("../clock.zig");
const run_module = @import("run.zig");
const db_module = @import("db.zig");
const Scheduler = @import("scheduler.zig");
const git_facts = @import("git_facts.zig");
const branch_ledger = @import("branch_ledger.zig");
const retention = @import("retention.zig");
const created_paths = @import("created_paths.zig");
const settings_table = @import("../settings/table.zig");
const cleanup = @import("cleanup.zig");
const lifetime = @import("lifetime.zig");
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
    const out = try @import("safe_root").run_git(gpa, io, .{
        .args = args,
        .cwd = .{ .path = cwd },
    });
    defer gpa.free(out.stdout);
    defer gpa.free(out.stderr);
    if (out.term != .exited or out.term.exited != 0) return error.GitFailed;
}

fn git_branch_exists(
    io: Io,
    gpa: std.mem.Allocator,
    cwd: []const u8,
    branch_name: []const u8,
) !bool {
    var ref_buf: [256]u8 = undefined;
    const ref = try std.mem.print(&ref_buf, "refs/heads/{s}", .{branch_name});
    const out = try @import("safe_root").run_git(gpa, io, .{
        .args = &.{ "show-ref", "--verify", "--quiet", ref },
        .cwd = .{ .path = cwd },
    });
    defer gpa.free(out.stdout);
    defer gpa.free(out.stderr);
    return out.term == .exited and out.term.exited == 0;
}

test "branch ledger: run ending 2 commits ahead records merge_pending in project.db" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Fresh temp git repo with a branch 2 commits ahead of main (from git_facts.test_repo).
    const repo = try git_facts.test_repo(arena, io, &tmp);
    const facts = (try git_facts.read(arena, io, repo)) orelse return error.NoFacts;
    try testing.expectEqual(@as(?u32, 2), facts.ahead);
    const report_git = try std.json.Stringify.valueAlloc(arena, facts, .{});

    // Fresh temp project.db.
    const db_path = try std.fs.path.joinZ(arena, &.{ repo, "project.db" });
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    var fake_clock: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };
    var runners: NullRunners = .{};
    var preparer: NullPreparer = .{};
    var scheduler = Scheduler.init(gpa, db, fake_clock.clock(), .{
        .runners = runners.runners(),
        .preparer = preparer.preparer(),
    });
    defer scheduler.deinit();

    var run: run_module.Run = .{ .report = .pass };
    try run.set(gpa, "id", "yw_ahead2");
    try run.set(gpa, "parent", "sup:s1");
    try run.set(gpa, "wt_branch", facts.branch);
    try run.set(gpa, "wt_tip", facts.head);
    try run.set(gpa, "report_git", report_git);
    const idx = try scheduler.start(run);
    try scheduler.send(.{ .turn_ended = .{ .run = idx, .end = .{ .done = "finished" } } });

    const row = (try branch_ledger.get(db, arena, "yw_ahead2")) orelse return error.MissingRow;
    try testing.expectEqualStrings(facts.branch, row.branch);
    try testing.expectEqualStrings(facts.head, row.tip);
    try testing.expectEqual(@as(u32, 2), row.ahead);
    try testing.expectEqual(branch_ledger.Disposition.merge_pending, row.disposition);
    try testing.expectEqualStrings(db_module.SENDER_YMIR, row.by);
    try testing.expectEqual(@as(?branch_ledger.Verdict, null), row.verdict);
}

test "branch ledger: merge sets merged through cleanup and skips bundle when merged" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Fresh temp git repo with main branch and a subagent worktree 2 commits ahead.
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try git_run(io, gpa, root, &.{ "init", "-q", "-b", "main" });
    try git_run(io, gpa, root, &.{ "config", "user.email", "test@ymir.local" });
    try git_run(io, gpa, root, &.{ "config", "user.name", "Test" });
    const base_file = try std.fs.path.join(arena, &.{ root, "base.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = base_file, .data = "base\n" });
    try git_run(io, gpa, root, &.{ "add", "base.txt" });
    try git_run(io, gpa, root, &.{ "commit", "-q", "-m", "base" });

    const wt_dir = try std.fs.path.join(arena, &.{ root, ".ymir", "local", "worktrees", "yw_m1" });
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(wt_dir).?);
    try git_run(io, gpa, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_m1", wt_dir, "main" });
    const f1 = try std.fs.path.join(arena, &.{ wt_dir, "a.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = f1, .data = "a\n" });
    try git_run(io, gpa, wt_dir, &.{ "add", "a.txt" });
    try git_run(io, gpa, wt_dir, &.{ "commit", "-q", "-m", "c1" });
    const f2 = try std.fs.path.join(arena, &.{ wt_dir, "b.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = f2, .data = "b\n" });
    try git_run(io, gpa, wt_dir, &.{ "add", "b.txt" });
    try git_run(io, gpa, wt_dir, &.{ "commit", "-q", "-m", "c2" });

    const facts = (try git_facts.read(arena, io, wt_dir)) orelse return error.NoFacts;
    try testing.expectEqual(@as(?u32, 2), facts.ahead);
    const report_git = try std.json.Stringify.valueAlloc(arena, facts, .{});

    const db_path = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    var fake_clock: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };
    var runners: NullRunners = .{};
    var preparer: NullPreparer = .{};
    var scheduler = Scheduler.init(gpa, db, fake_clock.clock(), .{
        .runners = runners.runners(),
        .preparer = preparer.preparer(),
    });
    defer scheduler.deinit();

    var run: run_module.Run = .{ .report = .pass };
    try run.set(gpa, "id", "yw_m1");
    try run.set(gpa, "parent", "sup:s1");
    try run.set(gpa, "wt_path", wt_dir);
    try run.set(gpa, "wt_branch", "ymir/yw_m1");
    try run.set(gpa, "wt_base", "main");
    try run.set(gpa, "wt_tip", facts.head);
    try run.set(gpa, "report_git", report_git);
    const idx = try scheduler.start(run);
    try scheduler.send(.{ .turn_ended = .{ .run = idx, .end = .{ .done = "done" } } });

    const before = (try branch_ledger.get(db, arena, "yw_m1")) orelse return error.MissingRow;
    try testing.expectEqual(branch_ledger.Disposition.merge_pending, before.disposition);

    // Merge ymir/yw_m1 into main.
    try git_run(io, gpa, root, &.{ "merge", "-q", "--ff-only", "ymir/yw_m1" });

    // Run cleanup sweep via Cleaner (which checks merged and removes worktree + branch).
    var exec: InlineExecutor = .{};
    var cleaner = try cleanup.Cleaner.init(gpa, io, exec.executor(), root, 100);
    defer cleaner.deinit();

    cleaner.sweep(&scheduler, fake_clock.clock().wall_ms());
    var done_tokens: usize = 0;
    var steps: u32 = 0;
    while (steps < 20 and done_tokens < exec.count) : (steps += 1) {
        const tok = exec.tokens[done_tokens];
        done_tokens += 1;
        try cleaner.finish(&scheduler, tok);
    }

    const after = (try branch_ledger.get(db, arena, "yw_m1")) orelse return error.MissingRow;
    try testing.expectEqual(branch_ledger.Disposition.merged, after.disposition);
    try testing.expectEqualStrings(facts.head, after.tip);
    try testing.expectEqualStrings("", after.bundle);
    var bbuf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bpath = branch_ledger.bundle_path_for(&bbuf, root, "yw_m1").?;
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, bpath, .{}));
}

test "branch ledger: purge removes run row, keeps branch row and run folder until final" {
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

    var fake_clock: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };
    var runners: NullRunners = .{};
    var preparer: NullPreparer = .{};
    var scheduler = Scheduler.init(gpa, db, fake_clock.clock(), .{
        .runners = runners.runners(),
        .preparer = preparer.preparer(),
    });
    defer scheduler.deinit();

    // Create run folder with a server file (session.db).
    const run_dir = try std.fs.path.join(arena, &.{ root, ".ymir", "local", "runs", "yw_p1" });
    try Io.Dir.cwd().createDirPath(io, run_dir);
    const sess_file = try std.fs.path.join(arena, &.{ run_dir, "session.db" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = sess_file, .data = "session" });

    var run: run_module.Run = .{ .report = .pass };
    try run.set(gpa, "id", "yw_p1");
    try run.set(gpa, "parent", "sup:s1");
    try run.set(gpa, "wt_branch", "ymir/yw_p1");
    try run.set(gpa, "wt_tip", "1111111111111111111111111111111111111111");
    try run.set(
        gpa,
        "report_git",
        "{\"head\":\"1111111111111111111111111111111111111111\"," ++
            "\"branch\":\"ymir/yw_p1\",\"ahead\":2}",
    );
    const idx = try scheduler.start(run);
    try scheduler.send(.{ .turn_ended = .{ .run = idx, .end = .{ .done = "done" } } });

    // Mark the end notice mail as read so the run is eligible for purge after grace.
    try db.exec("UPDATE mail SET read = 1, delivered = at WHERE run = 'yw_p1'");

    // Advance past purge grace period and run purge.
    const ret_ms = retention.max_age_ms_for(settings_table.RETENTION_DEFAULT_DAYS);
    const purge_now = 1_700_000_000_000 + ret_ms + lifetime.GRACE_MS + 1000;
    const outcome = try lifetime.purge(db, arena, &scheduler.actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = purge_now,
        .folders = .{ .io = io, .root = root },
    });
    try testing.expectEqual(@as(u32, 1), outcome.whole);

    // Run row must be gone.
    try testing.expect((try db_module.run_load(db, gpa, false)).len == 0);

    // Branch row must still exist with merge_pending!
    const kept = (try branch_ledger.get(db, arena, "yw_p1")) orelse return error.MissingRow;
    try testing.expectEqual(branch_ledger.Disposition.merge_pending, kept.disposition);

    // Run folder (and its session.db) must still exist because disposition is non-final.
    _ = try Io.Dir.cwd().statFile(io, sess_file, .{});
}

test "branch ledger: branch delete with no bundle is refused; with bundle writes file and deletes" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try git_run(io, gpa, root, &.{ "init", "-q", "-b", "main" });
    try git_run(io, gpa, root, &.{ "config", "user.email", "test@ymir.local" });
    try git_run(io, gpa, root, &.{ "config", "user.name", "Test" });
    const base_file = try std.fs.path.join(arena, &.{ root, "base.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = base_file, .data = "base\n" });
    try git_run(io, gpa, root, &.{ "add", "base.txt" });
    try git_run(io, gpa, root, &.{ "commit", "-q", "-m", "base" });

    const wt_dir = try std.fs.path.join(arena, &.{ root, "wt_del" });
    try git_run(io, gpa, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_del", wt_dir, "main" });
    const f1 = try std.fs.path.join(arena, &.{ wt_dir, "ahead.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = f1, .data = "ahead\n" });
    try git_run(io, gpa, wt_dir, &.{ "add", "ahead.txt" });
    try git_run(io, gpa, wt_dir, &.{ "commit", "-q", "-m", "ahead" });

    const memory = try arena.alloc(u8, 128 * 1024);

    // 1. Direct branch delete without bundle path is refused; branch stays.
    try testing.expectError(
        error.NoBundlePath,
        branch_ledger.delete_branch_with_bundle(
            io,
            memory,
            root,
            "ymir/yw_del",
            "",
            .{ .base = "main" },
            true,
        ),
    );
    try testing.expect(try git_branch_exists(io, gpa, root, "ymir/yw_del"));

    // 2. cleanup.remove without bundle path is refused; worktree and branch stay.
    const refused = try cleanup.remove(
        io,
        memory,
        root,
        wt_dir,
        "ymir/yw_del",
        "",
        .{ .base = "main" },
        true,
    );
    try testing.expectEqual(cleanup.Outcome{ .refused = .no_bundle }, refused);
    try testing.expect(try git_branch_exists(io, gpa, root, "ymir/yw_del"));

    // 3. cleanup.remove WITH a bundle path writes a verified bundle and deletes the branch.
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, root, "yw_del").?;
    const ok = try cleanup.remove(
        io,
        memory,
        root,
        wt_dir,
        "ymir/yw_del",
        bundle_path,
        .{ .base = "main" },
        true,
    );
    try testing.expectEqual(cleanup.Outcome{ .removed = true }, ok);
    try testing.expect(!(try git_branch_exists(io, gpa, root, "ymir/yw_del")));
    const stat = try Io.Dir.cwd().statFile(io, bundle_path, .{});
    try testing.expect(stat.size > 0);
    try branch_ledger.verify_bundle(io, memory, root, bundle_path);
}

test "branch ledger: query{from=branches} and model disposition rules" {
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

    try branch_ledger.record_run_end(
        db,
        "yw_q1",
        "ymir/yw_q1",
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        3,
        1_700_000_000_000,
    );

    // Closed-set enum validation: unknown string rejected at the edge.
    try testing.expectError(error.InvalidDisposition, branch_ledger.Disposition.parse("bogus"));
    try testing.expectError(error.InvalidVerdict, branch_ledger.Verdict.parse("lgtm"));

    // Model cannot set host-only dispositions or empty reason.
    try testing.expectError(
        error.DispositionNotAllowed,
        branch_ledger.set_disposition(
            db,
            io,
            "yw_q1",
            .merged,
            "sup:s1",
            "nope",
            1_700_000_001_000,
        ),
    );
    try testing.expectError(
        error.ReasonRequired,
        branch_ledger.set_disposition(
            db,
            io,
            "yw_q1",
            .rejected,
            "sup:s1",
            "   ",
            1_700_000_001_000,
        ),
    );

    // Model sets held_for_user with a reason.
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_q1",
        .held_for_user,
        "sup:s1",
        "waiting for user review",
        1_700_000_002_000,
    ));
    const updated = (try branch_ledger.get(db, arena, "yw_q1")) orelse return error.MissingRow;
    try testing.expectEqual(branch_ledger.Disposition.held_for_user, updated.disposition);
    try testing.expectEqualStrings("waiting for user review", updated.reason);

    // query{from="branches"} reads the row.
    const parsed_args = try std.json.parseFromSliceLeaky(
        query.Args,
        arena,
        "{\"from\":\"branches\",\"where\":{\"disposition\":\"held_for_user\"}}",
        .{},
    );
    const result = try query.run(
        .{
            .project = db,
            .planner = planner_db,
            .session = "",
            .caller = .{ .id = "sup:s1", .session = "s1", .cwd = root },
            .io = io,
            .root = root,
        },
        arena,
        parsed_args,
    );
    try testing.expect(!result.failed);
    try testing.expect(std.mem.find(u8, result.text, "yw_q1") != null);
    try testing.expect(std.mem.find(u8, result.text, "held_for_user") != null);
}

test "KEEP-S6: review run end files branch verdict from done status and summary" {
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

    // Target lane has a branch row.
    try branch_ledger.record_run_end(
        db,
        "yw_lane1",
        "ymir/yw_lane1",
        "dddddddddddddddddddddddddddddddddddddddd",
        2,
        1_700_000_000_000,
    );

    var fake_clock: clock_module.FakeClock = .{ .wall = 1_700_000_010_000 };
    var runners: NullRunners = .{};
    var preparer: NullPreparer = .{};
    var scheduler = Scheduler.init(gpa, db, fake_clock.clock(), .{
        .runners = runners.runners(),
        .preparer = preparer.preparer(),
    });
    defer scheduler.deinit();

    // 1. Review run (kind=review, of=yw_lane1) ends with done{status="issues", summary=S},
    // with no review{} call: host files verdict=changes and verdict_text=S.
    var rev1: run_module.Run = .{ .kind = .review, .role = .reviewer };
    try rev1.set(gpa, "id", "yw_rev1");
    try rev1.set(gpa, "parent", "sup:s1");
    try rev1.set(gpa, "of", "yw_lane1");
    const idx1 = try scheduler.start(rev1);
    try db_module.result_put(
        db,
        "yw_rev1",
        1_700_000_011_000,
        "{\"status\":\"issues\",\"summary\":\"missing null check\"}",
    );
    try scheduler.send(.{ .report = .{ .run = idx1, .status = .issues } });
    try scheduler.send(.{ .turn_ended = .{ .run = idx1, .end = .{ .done = "finished" } } });

    const row1 = (try branch_ledger.get(db, arena, "yw_lane1")) orelse return error.MissingRow;
    try testing.expectEqual(@as(?branch_ledger.Verdict, .changes), row1.verdict);
    try testing.expectEqualStrings("missing null check", row1.verdict_text);
    try testing.expectEqualStrings("yw_rev1", row1.verdict_run);

    // 2. Second review run ends with done{status="pass", summary=S2}, no review{} call:
    // host files verdict=approve.
    var rev2: run_module.Run = .{ .kind = .review, .role = .reviewer };
    try rev2.set(gpa, "id", "yw_rev2");
    try rev2.set(gpa, "parent", "sup:s1");
    try rev2.set(gpa, "of", "yw_lane1");
    const idx2 = try scheduler.start(rev2);
    try db_module.result_put(
        db,
        "yw_rev2",
        1_700_000_012_000,
        "{\"status\":\"pass\",\"summary\":\"all checks green\"}",
    );
    try scheduler.send(.{ .report = .{ .run = idx2, .status = .pass } });
    try scheduler.send(.{ .turn_ended = .{ .run = idx2, .end = .{ .done = "finished" } } });

    const row2 = (try branch_ledger.get(db, arena, "yw_lane1")) orelse return error.MissingRow;
    try testing.expectEqual(@as(?branch_ledger.Verdict, .approve), row2.verdict);
    try testing.expectEqualStrings("all checks green", row2.verdict_text);
    try testing.expectEqualStrings("yw_rev2", row2.verdict_run);
}

fn init_test_repo(
    io: Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    root: []const u8,
) !void {
    try git_run(io, gpa, root, &.{ "init", "-q", "-b", "main" });
    try git_run(io, gpa, root, &.{ "config", "user.email", "test@ymir.local" });
    try git_run(io, gpa, root, &.{ "config", "user.name", "Test" });
    const base_file = try std.fs.path.join(arena, &.{ root, "base.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = base_file, .data = "base\n" });
    try git_run(io, gpa, root, &.{ "add", "base.txt" });
    try git_run(io, gpa, root, &.{ "commit", "-q", "-m", "base" });
}

test "branch ledger: A1 bundle holds only base..tip without base objects" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_test_repo(io, gpa, arena, root);

    // Commit a 512 KiB incompressible blob on main (base).
    const big = try arena.alloc(u8, 512 * 1024);
    var prng = std.Random.DefaultPrng.init(0x5eed1234);
    prng.fill(big);
    const big_path = try std.fs.path.join(arena, &.{ root, "big.bin" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = big_path, .data = big });
    try git_run(io, gpa, root, &.{ "add", "big.bin" });
    try git_run(io, gpa, root, &.{ "commit", "-q", "-m", "large base history" });

    // Create a branch with one tiny commit ahead of main.
    const wt_dir = try std.fs.path.join(arena, &.{ root, "wt_a1" });
    try git_run(io, gpa, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_a1", wt_dir, "main" });
    const small_path = try std.fs.path.join(arena, &.{ wt_dir, "small.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = small_path, .data = "tiny change\n" });
    try git_run(io, gpa, wt_dir, &.{ "add", "small.txt" });
    try git_run(io, gpa, wt_dir, &.{ "commit", "-q", "-m", "tiny" });

    const memory = try arena.alloc(u8, 128 * 1024);
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, root, "yw_a1").?;
    const outcome = try branch_ledger.create_bundle(
        io,
        memory,
        root,
        "ymir/yw_a1",
        bundle_path,
        .{ .base = "main" },
    );
    try testing.expectEqual(branch_ledger.BundleOutcome.written, outcome);

    const stat = try Io.Dir.cwd().statFile(io, bundle_path, .{});
    // Bounded to base..tip: must not contain the 512 KiB base blob.
    try testing.expect(stat.size > 0);
    try testing.expect(stat.size < 64 * 1024);

    // Clone at main (base) and verify the bundle against that clone.
    const clone_dir = try std.fs.path.join(arena, &.{ root, "clone_at_base" });
    try git_run(io, gpa, root, &.{ "clone", "-q", "--branch", "main", root, clone_dir });
    try branch_ledger.verify_bundle(io, memory, clone_dir, bundle_path);

    // An unrelated empty repo lacks the base prerequisite, so verify must fail.
    const other_dir = try std.fs.path.join(arena, &.{ root, "unrelated_repo" });
    try Io.Dir.cwd().createDirPath(io, other_dir);
    try git_run(io, gpa, other_dir, &.{ "init", "-q", "-b", "main" });
    try testing.expectError(
        error.BundleVerifyFailed,
        branch_ledger.verify_bundle(io, memory, other_dir, bundle_path),
    );
}

test "branch ledger: A2 verify_bundle rejects corrupt bundle and refusal text is clear" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_test_repo(io, gpa, arena, root);
    const corrupt = try std.fs.path.join(arena, &.{ root, "corrupt.bundle" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = corrupt, .data = "not a git bundle\n" });

    const memory = try arena.alloc(u8, 128 * 1024);
    try testing.expectError(
        error.BundleVerifyFailed,
        branch_ledger.verify_bundle(io, memory, root, corrupt),
    );
    var err_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "branch delete refused: git bundle verification failed",
        branch_ledger.bundle_refusal_text(&err_buf, error.BundleVerifyFailed, 0),
    );
    try testing.expectEqualStrings(
        "branch delete refused: git bundle verification failed",
        (@as(cleanup.Refused, .bundle_verify_failed)).text(&err_buf),
    );
}

test "branch ledger: A3 empty base..tip skips bundle and deletes branch cleanly" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_test_repo(io, gpa, arena, root);
    const wt_dir = try std.fs.path.join(arena, &.{ root, "wt_a3" });
    try git_run(io, gpa, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_a3", wt_dir, "main" });

    const memory = try arena.alloc(u8, 128 * 1024);
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, root, "yw_a3").?;
    const outcome = try cleanup.remove(
        io,
        memory,
        root,
        wt_dir,
        "ymir/yw_a3",
        bundle_path,
        .{ .base = "main" },
        false,
    );
    try testing.expectEqual(cleanup.Outcome{ .removed = true }, outcome);
    try testing.expect(!(try git_branch_exists(io, gpa, root, "ymir/yw_a3")));
    // 0 commits ahead of base: no bundle file should be written.
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, bundle_path, .{}));
}

test "branch ledger: A4 merged deletes bundle; rejected, superseded, and held keep it" {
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

    const cases = [_]struct {
        id: []const u8,
        disp: branch_ledger.Disposition,
        expect_kept: bool,
    }{
        .{ .id = "yw_r_held", .disp = .held_for_user, .expect_kept = true },
        .{ .id = "yw_r_rej", .disp = .rejected, .expect_kept = true },
        .{ .id = "yw_r_sup", .disp = .superseded, .expect_kept = true },
        .{ .id = "yw_r_mrg", .disp = .merged, .expect_kept = false },
    };

    for (cases) |c| {
        var bbuf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
        const bpath = branch_ledger.bundle_path_for(&bbuf, root, c.id).?;
        try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(bpath).?);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = bpath, .data = "dummy bundle" });
        try branch_ledger.record_run_end(
            db,
            c.id,
            "ymir/test",
            "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            1,
            1_700_000_000_000,
        );
        try testing.expect(try branch_ledger.set_bundle(db, c.id, bpath));

        if (c.disp == .merged) {
            try testing.expect(try branch_ledger.mark_merged(db, io, c.id, 1_700_000_001_000));
        } else {
            try testing.expect(try branch_ledger.set_disposition(
                db,
                io,
                c.id,
                c.disp,
                "sup:s1",
                "reason",
                1_700_000_001_000,
            ));
        }

        const row = (try branch_ledger.get(db, arena, c.id)) orelse return error.MissingRow;
        if (c.expect_kept) {
            try testing.expectEqualStrings(bpath, row.bundle);
            _ = try Io.Dir.cwd().statFile(io, bpath, .{});
        } else {
            try testing.expectEqualStrings("", row.bundle);
            try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, bpath, .{}));
        }
    }
}

test "branch ledger: A4 oversized bundle is refused and keeps worktree and branch" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(@as(u64, 64 * 1024 * 1024), branch_ledger.BUNDLE_BYTES_MAX);

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_test_repo(io, gpa, arena, root);
    const wt_dir = try std.fs.path.join(arena, &.{ root, "wt_big" });
    try git_run(io, gpa, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_big", wt_dir, "main" });

    const payload = try arena.alloc(u8, 16 * 1024);
    var prng = std.Random.DefaultPrng.init(0xbeefcafe);
    prng.fill(payload);
    const f1 = try std.fs.path.join(arena, &.{ wt_dir, "payload.bin" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = f1, .data = payload });
    try git_run(io, gpa, wt_dir, &.{ "add", "payload.bin" });
    try git_run(io, gpa, wt_dir, &.{ "commit", "-q", "-m", "payload" });

    const memory = try arena.alloc(u8, 128 * 1024);
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, root, "yw_big").?;

    const outcome = try cleanup.remove(
        io,
        memory,
        root,
        wt_dir,
        "ymir/yw_big",
        bundle_path,
        .{ .base = "main", .max_bytes = 1024 },
        true,
    );
    try testing.expectEqual(cleanup.Outcome{ .refused = .{ .bundle_too_large = 1 } }, outcome);
    var err_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "branch delete refused: git bundle exceeds the 64 MiB limit; " ++
            "commits of the branch not in the base by patch (git cherry): 1",
        outcome.refused.text(&err_buf),
    );
    // Oversized bundle file was removed; worktree and branch both stay intact.
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, bundle_path, .{}));
    _ = try Io.Dir.cwd().statFile(io, wt_dir, .{});
    try testing.expect(try git_branch_exists(io, gpa, root, "ymir/yw_big"));
}

/// A repository whose main was rewritten: branch `old` keeps the history before the rewrite
/// (a 512 KiB blob and one more commit), main holds the same patches as new commits
/// (`cherry-pick -x`), and `lane` adds `lane.txt` on top of `old`. The merge-base of `lane`
/// and main is the rewrite point, so merge-base..lane holds the old history too.
fn init_rewritten_repo(
    io: Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    root: []const u8,
    lane: []const u8,
) !void {
    try init_test_repo(io, gpa, arena, root);
    try git_run(io, gpa, root, &.{ "switch", "-q", "-c", "old" });
    const big = try arena.alloc(u8, 512 * 1024);
    var prng = std.Random.DefaultPrng.init(0x0ddba11);
    prng.fill(big);
    const big_path = try std.fs.path.join(arena, &.{ root, "big.bin" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = big_path, .data = big });
    try git_run(io, gpa, root, &.{ "add", "big.bin" });
    try git_run(io, gpa, root, &.{ "commit", "-q", "-m", "old history" });
    const second_path = try std.fs.path.join(arena, &.{ root, "second.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = second_path, .data = "second\n" });
    try git_run(io, gpa, root, &.{ "add", "second.txt" });
    try git_run(io, gpa, root, &.{ "commit", "-q", "-m", "old second" });
    try git_run(io, gpa, root, &.{ "switch", "-q", "-c", lane });
    const lane_path = try std.fs.path.join(arena, &.{ root, "lane.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = lane_path, .data = "lane work\n" });
    try git_run(io, gpa, root, &.{ "add", "lane.txt" });
    try git_run(io, gpa, root, &.{ "commit", "-q", "-m", "lane work" });
    try git_run(io, gpa, root, &.{ "switch", "-q", "main" });
    try git_run(io, gpa, root, &.{ "cherry-pick", "-x", "main..old" });
}

test "branch ledger: rewritten history with every patch in main deletes the branch, no bundle" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_rewritten_repo(io, gpa, arena, root, "ymir/yw_rw1");
    try git_run(io, gpa, root, &.{ "cherry-pick", "-x", "ymir/yw_rw1" });
    const tip = try @import("safe_root").run_git(arena, io, .{
        .args = &.{ "rev-parse", "refs/heads/ymir/yw_rw1" },
        .cwd = .{ .path = root },
    });
    if (tip.term != .exited or tip.term.exited != 0) return error.GitFailed;

    // The compare-and-delete of subagent cleanup (housekeeping `remove_row`).
    const memory = try arena.alloc(u8, 128 * 1024);
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, root, "yw_rw1").?;
    const outcome = try branch_ledger.delete_ref_with_bundle(
        io,
        memory,
        root,
        "ymir/yw_rw1",
        std.mem.trim(u8, tip.stdout, " \n"),
        bundle_path,
        .{ .base = "main", .max_bytes = 64 * 1024 },
    );
    try testing.expectEqual(branch_ledger.BundleOutcome.not_needed, outcome);
    try testing.expect(!(try git_branch_exists(io, gpa, root, "ymir/yw_rw1")));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, bundle_path, .{}));
}

test "branch ledger: rewritten history with an unmerged patch bundles only that commit" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_rewritten_repo(io, gpa, arena, root, "ymir/yw_rw2");

    const memory = try arena.alloc(u8, 128 * 1024);
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, root, "yw_rw2").?;

    // A limit below the one commit's bundle: refused, and the text names the count.
    var diagnostics: branch_ledger.BundleDiagnostics = .{};
    try testing.expectError(error.BundleTooLarge, branch_ledger.delete_branch_with_bundle(
        io,
        memory,
        root,
        "ymir/yw_rw2",
        bundle_path,
        .{ .base = "main", .max_bytes = 16, .diagnostics = &diagnostics },
        true,
    ));
    try testing.expectEqual(1, diagnostics.unmerged_commits);
    var text_buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        "branch delete refused: git bundle exceeds the 64 MiB limit; " ++
            "commits of the branch not in the base by patch (git cherry): 1",
        branch_ledger.bundle_refusal_text(&text_buf, error.BundleTooLarge, 1),
    );
    try testing.expect(try git_branch_exists(io, gpa, root, "ymir/yw_rw2"));

    // The bundle holds the lane commit, not the 512 KiB blob of the old history.
    const outcome = try branch_ledger.delete_branch_with_bundle(
        io,
        memory,
        root,
        "ymir/yw_rw2",
        bundle_path,
        .{ .base = "main", .max_bytes = 64 * 1024 },
        true,
    );
    try testing.expectEqual(branch_ledger.BundleOutcome.written, outcome);
    try testing.expect(!(try git_branch_exists(io, gpa, root, "ymir/yw_rw2")));
    const stat = try Io.Dir.cwd().statFile(io, bundle_path, .{});
    try testing.expect(stat.size < 64 * 1024);
    try branch_ledger.verify_bundle(io, memory, root, bundle_path);
}

test "branch ledger: A5 force discard bundles before removing worktree or branch" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_test_repo(io, gpa, arena, root);

    const wt_dir = try std.fs.path.join(arena, &.{ root, "wt_a5" });
    try git_run(io, gpa, root, &.{ "worktree", "add", "-q", "-b", "ymir/yw_a5", wt_dir, "main" });
    const f1 = try std.fs.path.join(arena, &.{ wt_dir, "work.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = f1, .data = "unmerged work\n" });
    try git_run(io, gpa, wt_dir, &.{ "add", "work.txt" });
    try git_run(io, gpa, wt_dir, &.{ "commit", "-q", "-m", "unmerged" });

    // 1. Point bundle_path at an existing directory so git bundle create fails.
    const bad_bundle_dir = try std.fs.path.join(arena, &.{ root, "not_a_file_dir" });
    try Io.Dir.cwd().createDirPath(io, bad_bundle_dir);

    const memory = try arena.alloc(u8, 128 * 1024);
    const refused = try cleanup.remove(
        io,
        memory,
        root,
        wt_dir,
        "ymir/yw_a5",
        bad_bundle_dir,
        .{ .base = "main" },
        true,
    );
    try testing.expectEqual(cleanup.Outcome{ .refused = .no_bundle }, refused);
    // Worktree AND branch must both still exist!
    _ = try Io.Dir.cwd().statFile(io, wt_dir, .{});
    try testing.expect(try git_branch_exists(io, gpa, root, "ymir/yw_a5"));

    // 2. With a valid bundle path, force discard writes+verifies bundle, then removes both.
    var bundle_buf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bundle_path = branch_ledger.bundle_path_for(&bundle_buf, root, "yw_a5").?;
    const ok = try cleanup.remove(
        io,
        memory,
        root,
        wt_dir,
        "ymir/yw_a5",
        bundle_path,
        .{ .base = "main" },
        true,
    );
    try testing.expectEqual(cleanup.Outcome{ .removed = true }, ok);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, wt_dir, .{}));
    try testing.expect(!(try git_branch_exists(io, gpa, root, "ymir/yw_a5")));
    try branch_ledger.verify_bundle(io, memory, root, bundle_path);
}

test "branch ledger: KEEP-A2 orchestrator reads every verdict in full after reviewer purge" {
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

    const base_ms: i64 = 1_700_000_000_000;
    try branch_ledger.record_run_end(
        db,
        "yw_lane_a2",
        "ymir/yw_lane_a2",
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        2,
        base_ms,
    );

    const v1 = try arena.alloc(u8, 5200);
    @memset(v1, '1');
    @memcpy(v1[0..10], "V1_START::");
    @memcpy(v1[5190..5200], "::V1_END!!");
    const v2 = try arena.alloc(u8, 5200);
    @memset(v2, '2');
    @memcpy(v2[0..10], "V2_START::");
    @memcpy(v2[5190..5200], "::V2_END!!");

    try testing.expect(try branch_ledger.set_verdict(
        db,
        "yw_lane_a2",
        .changes,
        "yw_rev_a2_1",
        v1,
    ));
    try testing.expect(try branch_ledger.set_verdict(
        db,
        "yw_lane_a2",
        .approve,
        "yw_rev_a2_2",
        v2,
    ));

    // Seed both reviewer runs, their session.db files, and settled end notices.
    for ([_][]const u8{ "yw_rev_a2_1", "yw_rev_a2_2" }) |rid| {
        var r: run_module.Run = .{};
        try r.set(gpa, "id", rid);
        try r.set(gpa, "parent", "sup:s_a2");
        try r.set(gpa, "of", "yw_lane_a2");
        r.kind = .review;
        r.state = .done;
        r.told = true;
        r.ended_ms = base_ms + 1_000;
        r.cleanup = .deleted;
        defer r.deinit(gpa);
        try db_module.run_put(db, gpa, &r, "s_a2", null);

        var ins = try db.prepare(
            \\INSERT INTO mail (run, sender, recipient, text, at, read, delivered, kind)
            \\ VALUES (?1, 'ymir', 'sup:s_a2', 'done', ?2, 1, ?2, 'child_end')
        );
        defer ins.finalize();
        try ins.bind_text(1, rid);
        try ins.bind_int(2, base_ms + 1_001);
        _ = try ins.step();

        const run_dir = try std.fs.path.join(arena, &.{ root, ".ymir", "local", "runs", rid });
        try Io.Dir.cwd().createDirPath(io, run_dir);
        const sess = try std.fs.path.join(arena, &.{ run_dir, "session.db" });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = sess, .data = "rev-session" });
    }

    // Mark lane final so reviewer runs can be purged.
    try testing.expect(try branch_ledger.mark_merged(db, io, "yw_lane_a2", base_ms + 2_000));

    var actor: @import("actor.zig") = .init(gpa, .{});
    defer actor.deinit();
    const purged = try lifetime.purge(db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = base_ms + 1_001 +
            retention.max_age_ms_for(settings_table.RETENTION_DEFAULT_DAYS) +
            lifetime.GRACE_MS + 1_000,
        .folders = .{ .io = io, .root = root },
    });
    try testing.expectEqual(@as(u32, 2), purged.whole);
    try testing.expect(try db_module.run_get(db, arena, "yw_rev_a2_1") == null);
    try testing.expect(try db_module.run_get(db, arena, "yw_rev_a2_2") == null);

    // Orchestrator reads BOTH verdicts in full via query{from="reviews"}.
    const parsed_args = try std.json.parseFromSliceLeaky(
        query.Args,
        arena,
        "{\"from\":\"reviews\",\"where\":{\"lane\":\"yw_lane_a2\"}}",
        .{},
    );
    const result = try query.run(.{
        .project = db,
        .planner = planner_db,
        .session = "",
        .caller = .{ .id = "sup:s_a2", .session = "s_a2", .cwd = root },
        .io = io,
        .root = root,
    }, arena, parsed_args);
    try testing.expect(!result.failed);
    try testing.expect(std.mem.find(u8, result.text, v1) != null);
    try testing.expect(std.mem.find(u8, result.text, v2) != null);

    // branches.verdict_text keeps the standard CELL_BYTES_MAX marker.
    const branch_args = try std.json.parseFromSliceLeaky(
        query.Args,
        arena,
        "{\"from\":\"branches\",\"select\":[\"run\",\"verdict_text\"]," ++
            "\"where\":{\"run\":\"yw_lane_a2\"}}",
        .{},
    );
    const branch_res = try query.run(.{
        .project = db,
        .planner = planner_db,
        .session = "",
        .caller = .{ .id = "sup:s_a2", .session = "s_a2", .cwd = root },
        .io = io,
        .root = root,
    }, arena, branch_args);
    try testing.expect(!branch_res.failed);
    try testing.expect(std.mem.find(u8, branch_res.text, "::V2_END!!") == null);
    try testing.expect(std.mem.find(u8, branch_res.text, "bytes; substr(col,") != null);
}
fn write_fake_bundle(
    io: Io,
    arena: std.mem.Allocator,
    root: []const u8,
    run_id: []const u8,
    size: usize,
) ![]const u8 {
    const run_dir = try std.fs.path.join(arena, &.{ root, ".ymir", "local", "runs", run_id });
    try Io.Dir.cwd().createDirPath(io, run_dir);
    var bbuf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bpath = branch_ledger.bundle_path_for(&bbuf, root, run_id) orelse
        return error.PathTooLong;
    const owned = try arena.dupe(u8, bpath);
    const data = try arena.alloc(u8, size);
    @memset(data, 'b');
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = owned, .data = data });
    return owned;
}

fn bundle_exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

test "branch ledger: KEEP-A13 age prune of rejected and superseded records events" {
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

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const default_age = retention.max_age_ms_for(settings_table.RETENTION_DEFAULT_DAYS);
    const old_at = now_ms - default_age - 1_000;
    const fresh_at = now_ms - std.time.ms_per_day;

    const p_rej = try write_fake_bundle(io, arena, root, "yw_age_rej", 128);
    const p_sup = try write_fake_bundle(io, arena, root, "yw_age_sup", 256);
    const p_fresh = try write_fake_bundle(io, arena, root, "yw_age_fresh", 64);

    try branch_ledger.record_run_end(db, "yw_age_rej", "ymir/age-rej", "tip_rej_1", 1, old_at);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_age_rej", p_rej));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_age_rej",
        .rejected,
        "sup:s1",
        "old reject",
        old_at,
    ));

    try branch_ledger.record_run_end(db, "yw_age_sup", "ymir/age-sup", "tip_sup_2", 1, old_at);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_age_sup", p_sup));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_age_sup",
        .superseded,
        "sup:s1",
        "old superseded",
        old_at,
    ));

    try branch_ledger.record_run_end(
        db,
        "yw_age_fresh",
        "ymir/age-fresh",
        "tip_fresh_3",
        1,
        fresh_at,
    );
    try testing.expect(try branch_ledger.set_bundle(db, "yw_age_fresh", p_fresh));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_age_fresh",
        .rejected,
        "sup:s1",
        "recent reject",
        fresh_at,
    ));

    // Also verify automatic wiring through lifetime.purge.
    var actor: @import("actor.zig") = .init(gpa, .{});
    defer actor.deinit();
    _ = try lifetime.purge(db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = now_ms,
        .folders = .{ .io = io, .root = root },
    });

    try testing.expect(!bundle_exists(io, p_rej));
    try testing.expect(!bundle_exists(io, p_sup));
    try testing.expect(bundle_exists(io, p_fresh));

    const r_rej = (try branch_ledger.get(db, arena, "yw_age_rej")) orelse return error.MissingRow;
    const r_sup = (try branch_ledger.get(db, arena, "yw_age_sup")) orelse return error.MissingRow;
    const r_fresh = (try branch_ledger.get(db, arena, "yw_age_fresh")) orelse
        return error.MissingRow;
    try testing.expectEqualStrings("", r_rej.bundle);
    try testing.expectEqualStrings("", r_sup.bundle);
    try testing.expectEqualStrings(p_fresh, r_fresh.bundle);

    const events = try branch_ledger.list_events(db, arena, null);
    try testing.expectEqual(@as(usize, 2), events.len);
    try testing.expectEqualStrings("yw_age_rej", events[0].run);
    try testing.expectEqualStrings("ymir/age-rej", events[0].branch);
    try testing.expectEqualStrings("tip_rej_1", events[0].tip);
    try testing.expectEqual(@as(u64, 128), events[0].size);
    try testing.expectEqual(branch_ledger.PruneReason.age, events[0].reason);
    try testing.expectEqualStrings("yw_age_sup", events[1].run);
    try testing.expectEqualStrings("ymir/age-sup", events[1].branch);
    try testing.expectEqualStrings("tip_sup_2", events[1].tip);
    try testing.expectEqual(@as(u64, 256), events[1].size);
    try testing.expectEqual(branch_ledger.PruneReason.age, events[1].reason);
}

test "branch ledger: KEEP-A13 total-size prune deletes oldest first" {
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

    const now_ms: i64 = 10 * std.time.ms_per_day;
    const p1 = try write_fake_bundle(io, arena, root, "yw_tot_1", 100);
    const p2 = try write_fake_bundle(io, arena, root, "yw_tot_2", 100);
    const p3 = try write_fake_bundle(io, arena, root, "yw_tot_3", 100);

    try branch_ledger.record_run_end(db, "yw_tot_1", "ymir/t1", "sha1", 1, now_ms - 3_000);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_tot_1", p1));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_tot_1",
        .rejected,
        "sup:s1",
        "oldest",
        now_ms - 3_000,
    ));

    try branch_ledger.record_run_end(db, "yw_tot_2", "ymir/t2", "sha2", 1, now_ms - 2_000);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_tot_2", p2));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_tot_2",
        .superseded,
        "sup:s1",
        "middle",
        now_ms - 2_000,
    ));

    try branch_ledger.record_run_end(db, "yw_tot_3", "ymir/t3", "sha3", 1, now_ms - 1_000);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_tot_3", p3));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_tot_3",
        .rejected,
        "sup:s1",
        "newest",
        now_ms - 1_000,
    ));

    const outcome = try branch_ledger.prune_bundles(db, io, root, arena, now_ms, .{
        .max_total_bytes = 150,
    });
    try testing.expectEqual(@as(u32, 2), outcome.pruned);
    try testing.expectEqual(@as(u64, 200), outcome.bytes_freed);
    try testing.expectEqual(@as(u64, 100), outcome.remaining_bytes);
    try testing.expect(!outcome.over_limit_non_prunable);

    try testing.expect(!bundle_exists(io, p1));
    try testing.expect(!bundle_exists(io, p2));
    try testing.expect(bundle_exists(io, p3));

    const events = try branch_ledger.list_events(db, arena, null);
    try testing.expectEqual(@as(usize, 2), events.len);
    try testing.expectEqualStrings("yw_tot_1", events[0].run);
    try testing.expectEqual(branch_ledger.PruneReason.total, events[0].reason);
    try testing.expectEqual(@as(u64, 100), events[0].size);
    try testing.expectEqualStrings("yw_tot_2", events[1].run);
    try testing.expectEqual(branch_ledger.PruneReason.total, events[1].reason);
}

test "branch ledger: KEEP-A13 held and merge_pending never pruned over limit" {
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

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const default_age = retention.max_age_ms_for(settings_table.RETENTION_DEFAULT_DAYS);
    const old_at = now_ms - default_age - 5_000;
    const p_held = try write_fake_bundle(io, arena, root, "yw_hold_1", 200);
    const p_pend = try write_fake_bundle(io, arena, root, "yw_pend_1", 200);

    try branch_ledger.record_run_end(db, "yw_hold_1", "ymir/hold", "sha_h", 1, old_at);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_hold_1", p_held));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_hold_1",
        .held_for_user,
        "sup:s1",
        "keep for user",
        old_at,
    ));

    try branch_ledger.record_run_end(db, "yw_pend_1", "ymir/pend", "sha_p", 1, old_at);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_pend_1", p_pend));

    const outcome = try branch_ledger.prune_bundles(db, io, root, arena, now_ms, .{
        .max_total_bytes = 100,
    });
    try testing.expectEqual(@as(u32, 0), outcome.pruned);
    try testing.expectEqual(@as(u64, 400), outcome.remaining_bytes);
    try testing.expect(outcome.over_limit_non_prunable);
    try testing.expect(bundle_exists(io, p_held));
    try testing.expect(bundle_exists(io, p_pend));
    const events = try branch_ledger.list_events(db, arena, null);
    try testing.expectEqual(@as(usize, 0), events.len);
}

test "branch ledger: KEEP-A13 merged path unchanged and records no prune event" {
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

    const now_ms: i64 = 10 * std.time.ms_per_day;
    const p_merged = try write_fake_bundle(io, arena, root, "yw_m_unchanged", 128);
    try branch_ledger.record_run_end(db, "yw_m_unchanged", "ymir/m", "sha_m", 1, now_ms - 1_000);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_m_unchanged", p_merged));
    try testing.expect(try branch_ledger.mark_merged(db, io, "yw_m_unchanged", now_ms));

    try testing.expect(!bundle_exists(io, p_merged));
    const row = (try branch_ledger.get(db, arena, "yw_m_unchanged")) orelse return error.MissingRow;
    try testing.expectEqual(branch_ledger.Disposition.merged, row.disposition);
    try testing.expectEqualStrings("", row.bundle);

    const outcome = try branch_ledger.prune_bundles(db, io, root, arena, now_ms, .{});
    try testing.expectEqual(@as(u32, 0), outcome.pruned);
    const events = try branch_ledger.list_events(db, arena, null);
    try testing.expectEqual(@as(usize, 0), events.len);
}

test "branch ledger: KEEP-A13 missing file counts as size 0 and clears path with event" {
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

    const now_ms: i64 = 10 * std.time.ms_per_day;
    var bbuf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const missing_path = branch_ledger.bundle_path_for(&bbuf, root, "yw_missing_1") orelse
        return error.PathTooLong;

    try branch_ledger.record_run_end(
        db,
        "yw_missing_1",
        "ymir/missing",
        "sha_miss",
        1,
        now_ms - 1_000,
    );
    try testing.expect(try branch_ledger.set_bundle(db, "yw_missing_1", missing_path));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_missing_1",
        .rejected,
        "sup:s1",
        "file gone",
        now_ms - 1_000,
    ));

    const outcome = try branch_ledger.prune_bundles(db, io, root, arena, now_ms, .{});
    try testing.expectEqual(@as(u32, 1), outcome.pruned);
    try testing.expectEqual(@as(u64, 0), outcome.bytes_freed);

    const row = (try branch_ledger.get(db, arena, "yw_missing_1")) orelse return error.MissingRow;
    try testing.expectEqualStrings("", row.bundle);

    const events = try branch_ledger.list_events(db, arena, "yw_missing_1");
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqualStrings("yw_missing_1", events[0].run);
    try testing.expectEqualStrings("ymir/missing", events[0].branch);
    try testing.expectEqualStrings("sha_miss", events[0].tip);
    try testing.expectEqual(@as(u64, 0), events[0].size);
    try testing.expectEqual(branch_ledger.PruneReason.missing, events[0].reason);
}

test "branch ledger: KEEP-A13 prune_one refuses mismatched bundle path" {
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

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const old_at = now_ms - 60 * std.time.ms_per_day;
    const wrong_path = try std.fs.path.join(arena, &.{ root, "not-a-bundle.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = wrong_path, .data = "keep-me" });

    try branch_ledger.record_run_end(db, "yw_bad_path", "ymir/bad", "sha_bad", 1, old_at);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_bad_path", wrong_path));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_bad_path",
        .rejected,
        "sup:s1",
        "old",
        old_at,
    ));

    const outcome = try branch_ledger.prune_bundles(db, io, root, arena, now_ms, .{});
    try testing.expectEqual(@as(u32, 0), outcome.pruned);
    try testing.expect(bundle_exists(io, wrong_path));
    const row = (try branch_ledger.get(db, arena, "yw_bad_path")) orelse return error.MissingRow;
    try testing.expectEqualStrings(wrong_path, row.bundle);
    const events = try branch_ledger.list_events(db, arena, "yw_bad_path");
    try testing.expectEqual(@as(usize, 0), events.len);
}

test "branch ledger: KEEP-A13 prune marks the created bundle path removed" {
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

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const old_at = now_ms - 60 * std.time.ms_per_day;
    const run_dir = try std.fs.path.join(arena, &.{ root, ".ymir", "local", "runs", "yw_cp" });
    try Io.Dir.cwd().createDirPath(io, run_dir);
    var bbuf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bpath = branch_ledger.bundle_path_for(&bbuf, root, "yw_cp") orelse
        return error.PathTooLong;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = bpath, .data = "bundle" });

    try created_paths.record(db, "yw_cp", .bundle, bpath, old_at);
    try branch_ledger.record_run_end(db, "yw_cp", "ymir/cp", "sha_cp", 1, old_at);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_cp", bpath));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_cp",
        .rejected,
        "sup:s1",
        "old",
        old_at,
    ));

    const outcome = try branch_ledger.prune_bundles(db, io, root, arena, now_ms, .{});
    try testing.expectEqual(@as(u32, 1), outcome.pruned);
    try testing.expect(!bundle_exists(io, bpath));
    const open = try created_paths.list_open(db, arena, "yw_cp");
    try testing.expectEqual(@as(usize, 0), open.len);
}
