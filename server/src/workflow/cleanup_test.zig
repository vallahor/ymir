//! W5 tests (design section 6b): workflow self-cleanup binding, replay after cleanup,
//! and 30-day retention expiry of workflow runs and journal rows.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const clock_module = @import("../clock.zig");
const workers_db = @import("../workers/db.zig");
const run_module = @import("../workers/run.zig");
const Scheduler = @import("../workers/scheduler.zig");
const requests = @import("../workers/requests.zig");
const branch_ledger = @import("../workers/branch_ledger.zig");
const created_paths = @import("../workers/created_paths.zig");
const retention = @import("../workers/retention.zig");
const journal = @import("journal.zig");
const workflow_cleanup = @import("cleanup.zig");

const Run = run_module.Run;

const FakeRunners = struct {
    spawned: std.ArrayList([]u8) = .empty,

    fn deinit(self: *FakeRunners) void {
        for (self.spawned.items) |id| testing.allocator.free(id);
        self.spawned.deinit(testing.allocator);
    }

    const VTABLE: Scheduler.Runners.VTable = .{
        .spawn = on_spawn,
        .kill = on_kill,
    };

    fn runners(self: *FakeRunners) Scheduler.Runners {
        return .{ .context = self, .vtable = &VTABLE };
    }

    fn on_spawn(ctx: *anyopaque, run: *const Run) void {
        const self: *FakeRunners = @ptrCast(@alignCast(ctx));
        const copy = testing.allocator.dupe(u8, run.id) catch return;
        self.spawned.append(testing.allocator, copy) catch testing.allocator.free(copy);
    }

    fn on_kill(_: *anyopaque, _: *const Run) void {}
};

const FakePreparer = struct {
    fn preparer(self: *FakePreparer) Scheduler.Preparer {
        return .{ .context = self, .begin_fn = on_begin };
    }
    fn on_begin(_: *anyopaque, _: u32, _: *const Run) void {}
};

const Rig = struct {
    t: workers_db.TestDb,
    fake_clock: clock_module.FakeClock = .{ .wall = 100_000 },
    runners: FakeRunners = .{},
    preparer: FakePreparer = .{},

    fn init() !Rig {
        return .{ .t = try workers_db.TestDb.init() };
    }

    fn deinit(rig: *Rig) void {
        rig.runners.deinit();
        rig.t.deinit();
    }

    fn scheduler(rig: *Rig, slots_max: u32) Scheduler {
        return .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
            .io = testing.io,
            .config = .{ .slots_max = slots_max, .session_slots_max = slots_max },
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
        });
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

fn git_branch_exists(
    io: Io,
    gpa: std.mem.Allocator,
    cwd: []const u8,
    branch_name: []const u8,
) !bool {
    const ref = try std.fmt.allocPrint(gpa, "refs/heads/{s}", .{branch_name});
    defer gpa.free(ref);
    const out = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "rev-parse", "--verify", "--quiet", ref },
        .cwd = .{ .path = cwd },
    });
    defer gpa.free(out.stdout);
    defer gpa.free(out.stderr);
    return out.term == .exited and out.term.exited == 0;
}

fn init_git_repo(io: Io, gpa: std.mem.Allocator, root: []const u8) !void {
    try git_run(io, gpa, root, &.{ "init", "-b", "main" });
    try git_run(io, gpa, root, &.{ "config", "user.email", "test@example.com" });
    try git_run(io, gpa, root, &.{ "config", "user.name", "Test User" });
    const readme = try std.fs.path.join(gpa, &.{ root, "README.md" });
    defer gpa.free(readme);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = readme, .data = "base\n" });
    const build_zig = try std.fs.path.join(gpa, &.{ root, "build.zig" });
    defer gpa.free(build_zig);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = build_zig, .data = "// marker\n" });
    const gitignore = try std.fs.path.join(gpa, &.{ root, ".gitignore" });
    defer gpa.free(gitignore);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = gitignore,
        .data = ".zig-cache/\nzig-out/\n.ymir/local/\n",
    });
    try git_run(io, gpa, root, &.{ "add", "README.md", "build.zig", ".gitignore" });
    try git_run(io, gpa, root, &.{ "commit", "-m", "Initial commit" });
}

fn make_worktree_commit(
    io: Io,
    gpa: std.mem.Allocator,
    root: []const u8,
    wt_path: []const u8,
    branch: []const u8,
    file_name: []const u8,
    content: []const u8,
) !void {
    if (std.fs.path.dirname(wt_path)) |parent| {
        try Io.Dir.cwd().createDirPath(io, parent);
    }
    try git_run(io, gpa, root, &.{ "worktree", "add", "-b", branch, wt_path, "main" });
    const file_path = try std.fs.path.join(gpa, &.{ wt_path, file_name });
    defer gpa.free(file_path);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = file_path, .data = content });
    try git_run(io, gpa, wt_path, &.{ "add", file_name });
    try git_run(io, gpa, wt_path, &.{ "commit", "-m", "Child commit" });
}

fn path_exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

fn make_workflow(
    id: []const u8,
    parent: []const u8,
    name: []const u8,
    cwd: []const u8,
    code: []const u8,
) !Run {
    const gpa = testing.allocator;
    var r: Run = .{
        .role = .workflow,
        .worktree = false,
    };
    errdefer r.deinit(gpa);
    try r.set(gpa, "id", id);
    try r.set(gpa, "parent", parent);
    try r.set(gpa, "task", "workflow");
    try r.set(gpa, "cwd", cwd);
    try r.set(gpa, "workflow_name", name);
    try r.set(gpa, "workflow_code", code);
    return r;
}

fn make_child(
    id: []const u8,
    parent: []const u8,
    cwd: []const u8,
    wt_path: []const u8,
    wt_branch: []const u8,
    state: run_module.State,
) !Run {
    const gpa = testing.allocator;
    var r: Run = .{
        .state = state,
        .worktree = wt_path.len > 0,
        .ended_ms = if (state.terminal()) 50_000 else 0,
        .told = state.terminal(),
    };
    errdefer r.deinit(gpa);
    try r.set(gpa, "id", id);
    try r.set(gpa, "parent", parent);
    try r.set(gpa, "task", "child task");
    try r.set(gpa, "cwd", cwd);
    if (wt_path.len > 0) try r.set(gpa, "wt_path", wt_path);
    if (wt_branch.len > 0) try r.set(gpa, "wt_branch", wt_branch);
    try r.set(gpa, "worktree_base", "main");
    return r;
}

test "workflow cleanup: removes recorded worktree, branch, and build folders of merged child" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    // 1. Merged child with build folders (.zig-cache, zig-out) and worktree evidence.
    const child_merged = "yw_child_merged01";
    const wt_merged = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_merged },
    );
    const br_merged = "ymir/yw_child_merged01";
    try make_worktree_commit(io, gpa, root, wt_merged, br_merged, "feat.txt", "merged\n");
    try git_run(io, gpa, root, &.{ "merge", "--ff-only", br_merged });

    // Create build folders inside the worktree.
    const zig_cache = try std.fs.path.join(arena, &.{ wt_merged, ".zig-cache" });
    const zig_out = try std.fs.path.join(arena, &.{ wt_merged, "zig-out" });
    try Io.Dir.cwd().createDirPath(io, zig_cache);
    try Io.Dir.cwd().createDirPath(io, zig_out);
    const cache_f = try std.fs.path.join(arena, &.{ zig_cache, "obj.o" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cache_f, .data = "cache" });

    // Create evidence file inside worktree .ymir/local/runs/<child_id>/report.txt.
    const ev_dir = try std.fs.path.join(
        arena,
        &.{ wt_merged, ".ymir", "local", "runs", child_merged },
    );
    try Io.Dir.cwd().createDirPath(io, ev_dir);
    const ev_file = try std.fs.path.join(arena, &.{ ev_dir, "report.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ev_file, .data = "merged-evidence" });

    // 2. Abandoned (rejected, auto-prunable) child with unmerged commit -> must save bundle first.
    const child_rej = "yw_child_reject01";
    const wt_rej = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_rej },
    );
    const br_rej = "ymir/yw_child_reject01";
    try make_worktree_commit(io, gpa, root, wt_rej, br_rej, "abandoned.txt", "unmerged\n");
    const ev_rej_dir = try std.fs.path.join(
        arena,
        &.{ wt_rej, ".ymir", "local", "runs", child_rej },
    );
    try Io.Dir.cwd().createDirPath(io, ev_rej_dir);
    const ev_rej_file = try std.fs.path.join(arena, &.{ ev_rej_dir, "log.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = ev_rej_file, .data = "rejected-evidence" });

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf_id = "yw_wf_clean_0001";

    // Record created paths for both children.
    try created_paths.record(db, child_merged, .worktree, wt_merged, 10_000);
    try created_paths.record(db, child_merged, .branch, br_merged, 10_000);
    try created_paths.record(db, child_merged, .run_folder, ev_dir, 10_000);

    try created_paths.record(db, child_rej, .worktree, wt_rej, 10_000);
    try created_paths.record(db, child_rej, .branch, br_rej, 10_000);
    try created_paths.record(db, child_rej, .run_folder, ev_rej_dir, 10_000);
    try branch_ledger.record_run_end(db, child_rej, br_rej, "sha_rej", 1, 50_000);
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        child_rej,
        .rejected,
        "sup:s1",
        "abandoned",
        50_000,
    ));

    // Persist both terminal children in project.db.
    var cm = try make_child(child_merged, wf_id, root, wt_merged, br_merged, .done);
    defer cm.deinit(gpa);
    try workers_db.run_put(db, gpa, &cm, "session:s1", null);
    var cr = try make_child(child_rej, wf_id, root, wt_rej, br_rej, .done);
    defer cr.deinit(gpa);
    try workers_db.run_put(db, gpa, &cr, "session:s1", null);

    const code =
        \\local a = cleanup{run="yw_child_merged01"}
        \\local b = cleanup{run="yw_child_reject01"}
        \\if not a.ok then error("a failed: " .. tostring(a.reason)) end
        \\if not b.ok then error("b failed: " .. tostring(b.reason)) end
        \\return "removed:" .. tostring(#a.removed) .. "," .. tostring(#b.removed)
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "clean-wf", root, code));
    const wf = s.actor.get(wf_idx);
    try testing.expectEqual(run_module.State.done, wf.state);

    // Merged child: worktree, build folders, and branch are gone; evidence moved to out.
    try testing.expect(!path_exists(io, wt_merged));
    try testing.expect(!path_exists(io, zig_cache));
    try testing.expect(!try git_branch_exists(io, gpa, root, br_merged));
    const saved_merged_ev = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "runs", child_merged, "out", "report.txt" },
    );
    try testing.expect(path_exists(io, saved_merged_ev));

    // Abandoned child: worktree and branch are gone; evidence AND bundle saved first.
    try testing.expect(!path_exists(io, wt_rej));
    try testing.expect(!try git_branch_exists(io, gpa, root, br_rej));
    const saved_rej_ev = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "runs", child_rej, "out", "log.txt" },
    );
    try testing.expect(path_exists(io, saved_rej_ev));
    var bbuf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bpath = branch_ledger.bundle_path_for(&bbuf, root, child_rej) orelse
        return error.PathTooLong;
    try testing.expect(path_exists(io, bpath));

    // Journal recorded two done cleanup steps.
    const steps = try journal.journal_load(db, arena, wf_id);
    try testing.expectEqual(@as(usize, 2), steps.len);
    try testing.expectEqual(journal.Verb.cleanup, steps[0].verb);
    try testing.expectEqual(journal.State.done, steps[0].state);
    try testing.expectEqual(journal.Verb.cleanup, steps[1].verb);
    try testing.expectEqual(journal.State.done, steps[1].state);
}

test "workflow cleanup: refuses a live child" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const child_id = "yw_child_live0001";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_id },
    );
    const branch = "ymir/yw_child_live0001";
    try make_worktree_commit(io, gpa, root, wt_path, branch, "live.txt", "live\n");

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf_id = "yw_wf_live_00001";

    try created_paths.record(db, child_id, .worktree, wt_path, 10_000);
    try created_paths.record(db, child_id, .branch, branch, 10_000);
    var live_child = try make_child(child_id, wf_id, root, wt_path, branch, .running);
    defer live_child.deinit(gpa);
    try workers_db.run_put(db, gpa, &live_child, "session:s1", null);

    const code =
        \\local r = cleanup{run="yw_child_live0001"}
        \\if r.ok then error("expected refusal") end
        \\if #r.removed ~= 0 then error("expected zero removed") end
        \\return r.reason
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "live-wf", root, code));
    const wf = s.actor.get(wf_idx);
    try testing.expectEqual(run_module.State.done, wf.state);
    try testing.expect(std.mem.find(u8, wf.result, "live") != null);
    try testing.expect(path_exists(io, wt_path));
    try testing.expect(try git_branch_exists(io, gpa, root, branch));
}

test "workflow cleanup: refuses an unmerged child that is not auto-prunable" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const child_id = "yw_child_unmrg001";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_id },
    );
    const branch = "ymir/yw_child_unmrg001";
    try make_worktree_commit(io, gpa, root, wt_path, branch, "unmerged.txt", "work\n");

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf_id = "yw_wf_unmrg_0001";

    try created_paths.record(db, child_id, .worktree, wt_path, 10_000);
    try created_paths.record(db, child_id, .branch, branch, 10_000);
    try branch_ledger.record_run_end(db, child_id, branch, "sha_unmrg", 1, 50_000);
    var child = try make_child(child_id, wf_id, root, wt_path, branch, .done);
    defer child.deinit(gpa);
    try workers_db.run_put(db, gpa, &child, "session:s1", null);

    const code =
        \\local r = cleanup{run="yw_child_unmrg001"}
        \\if r.ok then error("expected refusal") end
        \\if #r.removed ~= 0 then error("expected zero removed") end
        \\return r.reason
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "unmrg-wf", root, code));
    const wf = s.actor.get(wf_idx);
    try testing.expectEqual(run_module.State.done, wf.state);
    try testing.expect(std.mem.find(u8, wf.result, "merged") != null);
    try testing.expect(path_exists(io, wt_path));
    try testing.expect(try git_branch_exists(io, gpa, root, branch));
}

test "workflow cleanup: a path not in created_path stays" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const child_id = "yw_child_scope001";
    const recorded_scratch = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "scratch", child_id },
    );
    const unrecorded_dir = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "unrecorded_keep" },
    );
    try Io.Dir.cwd().createDirPath(io, recorded_scratch);
    try Io.Dir.cwd().createDirPath(io, unrecorded_dir);
    const keep_file = try std.fs.path.join(arena, &.{ unrecorded_dir, "keep.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = keep_file, .data = "must stay" });

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf_id = "yw_wf_scope_0001";

    // Only record recorded_scratch; do NOT record unrecorded_dir.
    try created_paths.record(db, child_id, .scratch, recorded_scratch, 10_000);
    var child = try make_child(child_id, wf_id, root, "", "", .done);
    defer child.deinit(gpa);
    try workers_db.run_put(db, gpa, &child, "session:s1", null);

    const code =
        \\local r = cleanup{run="yw_child_scope001"}
        \\if not r.ok then error("cleanup failed: " .. tostring(r.reason)) end
        \\return tostring(#r.removed)
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "scope-wf", root, code));
    const wf = s.actor.get(wf_idx);
    try testing.expectEqual(run_module.State.done, wf.state);
    try testing.expectEqualStrings("1", wf.result);
    try testing.expect(!path_exists(io, recorded_scratch));
    try testing.expect(path_exists(io, keep_file));
}

test "workflow cleanup: replay after cleanup returns journaled result with no effect" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const child_id = "yw_child_rply0001";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_id },
    );
    const branch = "ymir/yw_child_rply0001";
    try make_worktree_commit(io, gpa, root, wt_path, branch, "ok.txt", "ok\n");
    try git_run(io, gpa, root, &.{ "merge", "--ff-only", branch });

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf_id = "yw_wf_replay_001";

    try created_paths.record(db, child_id, .worktree, wt_path, 10_000);
    try created_paths.record(db, child_id, .branch, branch, 10_000);
    var child = try make_child(child_id, wf_id, root, wt_path, branch, .done);
    defer child.deinit(gpa);
    try workers_db.run_put(db, gpa, &child, "session:s1", null);

    // Step 1 cleans the child; then fails until mail arrives so we can resume after cleanup.
    const code =
        \\local c = cleanup{run="yw_child_rply0001"}
        \\if not c.ok then error("cleanup failed: " .. tostring(c.reason)) end
        \\local m = state.mail{}
        \\if #m == 0 then error("waiting for resume mail") end
        \\return "replayed:" .. tostring(#c.removed)
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "replay-wf", root, code));
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    try testing.expect(!path_exists(io, wt_path));

    // Deliver mail, then resume by workflow name. Replay must return journaled cleanup result
    // without touching git or failing because the worktree is already gone.
    _ = try workers_db.mail_send(db, .{
        .event_kind = .message,
        .recipient = wf_id,
        .sender = "session:s1",
        .text = "go",
    }, 100_001);
    const seq = try requests.send(
        db,
        gpa,
        "session:s1",
        .{ .kind = .@"resume", .id = "replay-wf", .text = "continue" },
        100_002,
    );
    const key = try workers_db.control_key(gpa, seq);
    defer gpa.free(key);
    _ = try requests.serve(&s);
    const reply_raw = (try workers_db.reply_row_take(db, gpa, key)).?;
    defer gpa.free(reply_raw);
    const reply = try requests.parse_reply(arena, reply_raw);
    try testing.expect(reply.ok);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("replayed:2", s.actor.get(wf_idx).result);
}

test "workflow retention: expired workflow run loses journal rows at prune_pass, held keeps them" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const at_40d = now_ms - 40 * std.time.ms_per_day;
    const at_10d = now_ms - 10 * std.time.ms_per_day;

    // 1. Expired workflow run (40 days old, not held).
    const wf_expired = "yw_wf_exp_000001";
    var r_exp = try make_workflow(wf_expired, "session:s1", "old-wf", root, "return 'ok'");
    defer r_exp.deinit(gpa);
    r_exp.state = .done;
    r_exp.ended_ms = at_40d;
    r_exp.told = true;
    try workers_db.run_put(db, gpa, &r_exp, "session:s1", null);
    const s1 = try journal.journal_begin(db, wf_expired, .start, "{\"task\":\"a\"}", at_40d);
    try journal.journal_end(db, s1, .{ .done = "{\"run\":\"yw_c1\"}" }, at_40d + 10);
    const s2 = try journal.journal_begin(db, wf_expired, .cleanup, "{\"run\":\"yw_c1\"}", at_40d);
    try journal.journal_end(db, s2, .{ .done = "{\"ok\":true}" }, at_40d + 20);

    // 2. Held workflow run (40 days old, held_for_user in branch ledger).
    const wf_held = "yw_wf_held_00001";
    var r_held = try make_workflow(wf_held, "session:s1", "held-wf", root, "return 'ok'");
    defer r_held.deinit(gpa);
    r_held.state = .done;
    r_held.ended_ms = at_40d;
    r_held.told = true;
    try workers_db.run_put(db, gpa, &r_held, "session:s1", null);
    const h1 = try journal.journal_begin(db, wf_held, .start, "{\"task\":\"b\"}", at_40d);
    try journal.journal_end(db, h1, .{ .done = "{\"run\":\"yw_c2\"}" }, at_40d + 10);
    try branch_ledger.record_run_end(db, wf_held, "ymir/wf_held", "sha_held", 1, at_40d);
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        wf_held,
        .held_for_user,
        "user",
        "keep forever",
        at_40d,
    ));

    // 3. Recent workflow run (10 days old, within default 30-day retention).
    const wf_recent = "yw_wf_rec_000001";
    var r_rec = try make_workflow(wf_recent, "session:s1", "recent-wf", root, "return 'ok'");
    defer r_rec.deinit(gpa);
    r_rec.state = .done;
    r_rec.ended_ms = at_10d;
    r_rec.told = true;
    try workers_db.run_put(db, gpa, &r_rec, "session:s1", null);
    const r1 = try journal.journal_begin(db, wf_recent, .start, "{\"task\":\"c\"}", at_10d);
    try journal.journal_end(db, r1, .{ .done = "{\"run\":\"yw_c3\"}" }, at_10d + 10);

    // Run prune_pass with default 30-day retention.
    _ = try retention.prune_pass(db, io, root, arena, now_ms, .{
        .max_age_ms = retention.max_age_ms_for(30),
    });

    // Expired workflow lost its journal rows; held and recent kept theirs.
    const exp_steps = try journal.journal_load(db, arena, wf_expired);
    try testing.expectEqual(@as(usize, 0), exp_steps.len);

    const held_steps = try journal.journal_load(db, arena, wf_held);
    try testing.expectEqual(@as(usize, 1), held_steps.len);

    const rec_steps = try journal.journal_load(db, arena, wf_recent);
    try testing.expectEqual(@as(usize, 1), rec_steps.len);
}

test "workflow retention: prune event row lists removed workflow rows" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const at_40d = now_ms - 40 * std.time.ms_per_day;

    const wf_id = "yw_wf_ev_0000001";
    var r = try make_workflow(wf_id, "session:s1", "ev-wf", root, "return 'ok'");
    defer r.deinit(gpa);
    r.state = .done;
    r.ended_ms = at_40d;
    r.told = true;
    try workers_db.run_put(db, gpa, &r, "session:s1", null);
    const s1 = try journal.journal_begin(db, wf_id, .start, "{\"task\":\"a\"}", at_40d);
    try journal.journal_end(db, s1, .{ .done = "{\"run\":\"yw_c1\"}" }, at_40d + 10);
    const s2 = try journal.journal_begin(db, wf_id, .wait, "{}", at_40d);
    try journal.journal_end(db, s2, .{ .done = "{\"runs\":[]}" }, at_40d + 20);
    const s3 = try journal.journal_begin(db, wf_id, .cleanup, "{\"run\":\"yw_c1\"}", at_40d);
    try journal.journal_end(db, s3, .{ .done = "{\"ok\":true}" }, at_40d + 30);

    _ = try retention.prune_pass(db, io, root, arena, now_ms, .{
        .max_age_ms = retention.max_age_ms_for(30),
    });

    const events = try branch_ledger.list_events(db, arena, wf_id);
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqualStrings(wf_id, events[0].run);
    try testing.expectEqual(branch_ledger.PruneReason.age, events[0].reason);
    try testing.expectEqualStrings("workflow_step", events[0].branch);
    try testing.expect(std.mem.find(u8, events[0].tip, "1:start") != null);
    try testing.expect(std.mem.find(u8, events[0].tip, "2:wait") != null);
    try testing.expect(std.mem.find(u8, events[0].tip, "3:cleanup") != null);
}

test "workflow cleanup: rebuild_worktree restores cleaned branch and worktree from bundle" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const child_id = "yw_child_rebld01";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_id },
    );
    const branch = "ymir/yw_child_rebld01";
    try make_worktree_commit(io, gpa, root, wt_path, branch, "saved.txt", "bundle-content\n");

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf_id = "yw_wf_rebld_0001";

    try created_paths.record(db, child_id, .worktree, wt_path, 10_000);
    try created_paths.record(db, child_id, .branch, branch, 10_000);
    try branch_ledger.record_run_end(db, child_id, branch, "sha_rebld", 1, 50_000);
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        child_id,
        .rejected,
        "sup:s1",
        "abandoned",
        50_000,
    ));
    var child = try make_child(child_id, wf_id, root, wt_path, branch, .done);
    defer child.deinit(gpa);
    try workers_db.run_put(db, gpa, &child, "session:s1", null);

    // Clean the abandoned child first (saves bundle, removes worktree and branch).
    const code =
        \\local c = cleanup{run="yw_child_rebld01"}
        \\if not c.ok then error("cleanup failed: " .. tostring(c.reason)) end
        \\return "ok"
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "rebld-wf", root, code));
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expect(!path_exists(io, wt_path));
    try testing.expect(!try git_branch_exists(io, gpa, root, branch));

    // Rebuild the worktree from the saved bundle.
    try workflow_cleanup.rebuild_worktree(db, io, arena, root, child_id, wt_path, 200_000);
    try testing.expect(path_exists(io, wt_path));
    try testing.expect(try git_branch_exists(io, gpa, root, branch));
    const restored_file = try std.fs.path.join(arena, &.{ wt_path, "saved.txt" });
    try testing.expect(path_exists(io, restored_file));
}
