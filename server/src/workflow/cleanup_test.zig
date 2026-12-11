//! W5 tests (design section 6b): workflow self-cleanup binding, replay after cleanup,
//! and 30-day retention expiry of workflow runs and journal rows.

const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const clock_module = @import("../clock.zig");
const store = @import("../store/store.zig");
const subagents_db = @import("../subagent/db.zig");
const run_module = @import("../subagent/run.zig");
const run_summary = @import("../subagent/run_summary.zig");
const Scheduler = @import("../subagent/scheduler.zig");
const requests = @import("../subagent/requests.zig");
const branch_ledger = @import("../subagent/branch_ledger.zig");
const commitments = @import("../subagent/commitments.zig");
const created_paths = @import("../subagent/created_paths.zig");
const retention = @import("../subagent/retention.zig");
const lifetime = @import("../subagent/lifetime.zig");
const Actor = @import("../subagent/actor.zig");
const paths = @import("../platform/paths.zig");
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
    t: subagents_db.TestDb,
    fake_clock: clock_module.FakeClock = .{ .wall = 100_000 },
    runners: FakeRunners = .{},
    preparer: FakePreparer = .{},

    fn init() !Rig {
        return .{ .t = try subagents_db.TestDb.init() };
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
    const ref = try std.fmt.allocPrint(gpa, "refs/heads/{s}", .{branch_name});
    defer gpa.free(ref);
    const out = try @import("safe_root").run_git(gpa, io, .{
        .args = &.{ "rev-parse", "--verify", "--quiet", ref },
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
    try subagents_db.run_put(db, gpa, &cm, "session:s1", null);
    var cr = try make_child(child_rej, wf_id, root, wt_rej, br_rej, .done);
    defer cr.deinit(gpa);
    try subagents_db.run_put(db, gpa, &cr, "session:s1", null);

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
    try subagents_db.run_put(db, gpa, &live_child, "session:s1", null);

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
    try subagents_db.run_put(db, gpa, &child, "session:s1", null);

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
    const recorded_scratch = try paths.run_file(arena, .native, root, .scratch, child_id);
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
    try subagents_db.run_put(db, gpa, &child, "session:s1", null);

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
    try subagents_db.run_put(db, gpa, &child, "session:s1", null);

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
    _ = try subagents_db.mail_send(db, .{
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
    const key = try subagents_db.control_key(gpa, seq);
    defer gpa.free(key);
    _ = try requests.serve(&s);
    const reply_raw = (try subagents_db.reply_row_take(db, gpa, key)).?;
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
    try subagents_db.run_put(db, gpa, &r_exp, "session:s1", null);
    try insert_settled_notice(db, wf_expired, at_40d);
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
    try subagents_db.run_put(db, gpa, &r_held, "session:s1", null);
    try insert_settled_notice(db, wf_held, at_40d);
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
    try subagents_db.run_put(db, gpa, &r_rec, "session:s1", null);
    const r1 = try journal.journal_begin(db, wf_recent, .start, "{\"task\":\"c\"}", at_10d);
    try journal.journal_end(db, r1, .{ .done = "{\"run\":\"yw_c3\"}" }, at_10d + 10);

    // Run lifetime.purge with default 30-day retention.
    var actor: Actor = .init(gpa, .{});
    defer actor.deinit();
    _ = try lifetime.purge(db, arena, &actor, .{
        .scope = .legacy,
        .dry = false,
        .now_ms = now_ms,
        .folders = .{ .io = io, .root = root },
        .retention_days = 30,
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
    try subagents_db.run_put(db, gpa, &r, "session:s1", null);
    try insert_settled_notice(db, wf_id, at_40d);
    const s1 = try journal.journal_begin(db, wf_id, .start, "{\"task\":\"a\"}", at_40d);
    try journal.journal_end(db, s1, .{ .done = "{\"run\":\"yw_c1\"}" }, at_40d + 10);
    const s2 = try journal.journal_begin(db, wf_id, .wait, "{}", at_40d);
    try journal.journal_end(db, s2, .{ .done = "{\"runs\":[]}" }, at_40d + 20);
    const s3 = try journal.journal_begin(db, wf_id, .cleanup, "{\"run\":\"yw_c1\"}", at_40d);
    try journal.journal_end(db, s3, .{ .done = "{\"ok\":true}" }, at_40d + 30);

    var actor: Actor = .init(gpa, .{});
    defer actor.deinit();
    _ = try lifetime.purge(db, arena, &actor, .{
        .scope = .legacy,
        .dry = false,
        .now_ms = now_ms,
        .folders = .{ .io = io, .root = root },
        .retention_days = 30,
    });

    const events = try branch_ledger.list_workflow_events(db, arena, wf_id);
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqualStrings(wf_id, events[0].run);
    try testing.expectEqual(branch_ledger.PruneReason.age, events[0].reason);
    try testing.expectEqualStrings(branch_ledger.WORKFLOW_EVENT_BRANCH, events[0].branch);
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
    try subagents_db.run_put(db, gpa, &child, "session:s1", null);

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

fn insert_settled_notice(db: subagents_db.Db, run_id: []const u8, at_ms: i64) !void {
    var stmt = try db.prepare(
        \\INSERT INTO mail (recipient, sender, run, kind, text, at, delivered, read, failed)
        \\ VALUES ('session:s1', 'ymir', ?1, 'child_end', 'done', ?2, ?2, 1, '')
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    try stmt.bind_int(2, at_ms);
    _ = try stmt.step();
}

fn count_branch_events_raw(db: subagents_db.Db, run_id: []const u8) !i64 {
    var stmt = try db.prepare("SELECT count(*) FROM branch_event WHERE run = ?1");
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    if (!try stmt.step()) return 0;
    return stmt.column_int(0);
}

test "workflow retention B1: workflow with child keeps journal and records no duplicate events" {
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
    try branch_ledger.ensure(db);

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const at_40d = now_ms - 40 * std.time.ms_per_day;
    const at_5d = now_ms - 5 * std.time.ms_per_day;

    const wf_id = "yw_wf_b1_0000001";
    var wf = try make_workflow(wf_id, "session:s1", "b1-wf", root, "return 'ok'");
    defer wf.deinit(gpa);
    wf.state = .done;
    wf.ended_ms = at_40d;
    wf.told = true;
    try subagents_db.run_put(db, gpa, &wf, "session:s1", null);
    const s1 = try journal.journal_begin(db, wf_id, .start, "{\"task\":\"a\"}", at_40d);
    try journal.journal_end(db, s1, .{ .done = "{\"run\":\"yw_ch_b1_0000001\"}" }, at_40d + 10);

    // Recent terminal child still in `run`: NO_CHILD must block deleting the parent
    // and its journal.
    var ch = try make_child("yw_ch_b1_0000001", wf_id, root, "", "", .done);
    defer ch.deinit(gpa);
    ch.ended_ms = at_5d;
    ch.told = true;
    try subagents_db.run_put(db, gpa, &ch, "session:s1", null);

    var actor: Actor = .init(gpa, .{});
    defer actor.deinit();

    // Run two purge passes (which also call retention.prune_pass).
    for (0..2) |_| {
        _ = try lifetime.purge(db, arena, &actor, .{
            .scope = .legacy,
            .dry = false,
            .now_ms = now_ms,
            .folders = .{ .io = io, .root = root },
            .retention_days = 30,
        });
    }

    // Parent run and its journal must remain intact; no branch_event rows recorded.
    var loaded_wf = try subagents_db.run_get(db, gpa, wf_id);
    defer if (loaded_wf) |*r| r.deinit(gpa);
    try testing.expect(loaded_wf != null);
    const steps = try journal.journal_load(db, arena, wf_id);
    try testing.expectEqual(@as(usize, 1), steps.len);
    try testing.expectEqual(@as(i64, 0), try count_branch_events_raw(db, wf_id));
}

test "workflow retention B2: lifetime.purge expires unheld workflow with event and keeps held" {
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
    try branch_ledger.ensure(db);

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const at_40d = now_ms - 40 * std.time.ms_per_day;
    const at_10d = now_ms - 10 * std.time.ms_per_day;

    // 1. Expired unheld workflow run with settled child_end notice.
    const wf_exp = "yw_wf_b2_exp0001";
    var r_exp = try make_workflow(wf_exp, "session:s1", "b2-exp", root, "return 'ok'");
    defer r_exp.deinit(gpa);
    r_exp.state = .done;
    r_exp.ended_ms = at_40d;
    r_exp.told = true;
    try subagents_db.run_put(db, gpa, &r_exp, "session:s1", null);
    const e1 = try journal.journal_begin(db, wf_exp, .start, "{\"task\":\"a\"}", at_40d);
    try journal.journal_end(db, e1, .{ .done = "{\"run\":\"yw_c1\"}" }, at_40d + 10);
    const e2 = try journal.journal_begin(db, wf_exp, .cleanup, "{\"run\":\"yw_c1\"}", at_40d);
    try journal.journal_end(db, e2, .{ .done = "{\"ok\":true}" }, at_40d + 20);
    var mail_exp = try db.prepare(
        \\INSERT INTO mail (recipient, sender, run, kind, text, at, delivered, read, failed)
        \\ VALUES ('session:s1', 'ymir', ?1, 'child_end', 'done', ?2, ?2, 1, '')
    );
    defer mail_exp.finalize();
    try mail_exp.bind_text(1, wf_exp);
    try mail_exp.bind_int(2, at_40d);
    _ = try mail_exp.step();

    // 2. Expired HELD workflow run (held_for_user in branch ledger).
    const wf_held = "yw_wf_b2_held001";
    var r_held = try make_workflow(wf_held, "session:s1", "b2-held", root, "return 'ok'");
    defer r_held.deinit(gpa);
    r_held.state = .done;
    r_held.ended_ms = at_40d;
    r_held.told = true;
    try subagents_db.run_put(db, gpa, &r_held, "session:s1", null);
    const h1 = try journal.journal_begin(db, wf_held, .start, "{\"task\":\"b\"}", at_40d);
    try journal.journal_end(db, h1, .{ .done = "{\"run\":\"yw_c2\"}" }, at_40d + 10);
    try branch_ledger.record_run_end(db, wf_held, "ymir/wf_b2_held", "sha_b2", 1, at_40d);
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        wf_held,
        .held_for_user,
        "user",
        "keep forever",
        at_40d,
    ));
    var mail_held = try db.prepare(
        \\INSERT INTO mail (recipient, sender, run, kind, text, at, delivered, read, failed)
        \\ VALUES ('session:s1', 'ymir', ?1, 'child_end', 'done', ?2, ?2, 1, '')
    );
    defer mail_held.finalize();
    try mail_held.bind_text(1, wf_held);
    try mail_held.bind_int(2, at_40d);
    _ = try mail_held.step();

    // 3. Recent workflow run (10 days old).
    const wf_rec = "yw_wf_b2_rec0001";
    var r_rec = try make_workflow(wf_rec, "session:s1", "b2-rec", root, "return 'ok'");
    defer r_rec.deinit(gpa);
    r_rec.state = .done;
    r_rec.ended_ms = at_10d;
    r_rec.told = true;
    try subagents_db.run_put(db, gpa, &r_rec, "session:s1", null);
    const k1 = try journal.journal_begin(db, wf_rec, .start, "{\"task\":\"c\"}", at_10d);
    try journal.journal_end(db, k1, .{ .done = "{\"run\":\"yw_c3\"}" }, at_10d + 10);

    var actor: Actor = .init(gpa, .{});
    defer actor.deinit();

    _ = try lifetime.purge(db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = now_ms,
        .folders = .{ .io = io, .root = root },
        .retention_days = 30,
    });

    // Expired unheld workflow went with its journal AND recorded one branch_event row.
    var gone_exp = try subagents_db.run_get(db, gpa, wf_exp);
    defer if (gone_exp) |*r| r.deinit(gpa);
    try testing.expect(gone_exp == null);
    try testing.expectEqual(@as(usize, 0), (try journal.journal_load(db, arena, wf_exp)).len);
    try testing.expectEqual(@as(i64, 1), try count_branch_events_raw(db, wf_exp));

    // Held workflow kept its run row and journal, and recorded no event.
    var kept_held = try subagents_db.run_get(db, gpa, wf_held);
    defer if (kept_held) |*r| r.deinit(gpa);
    try testing.expect(kept_held != null);
    try testing.expectEqual(@as(usize, 1), (try journal.journal_load(db, arena, wf_held)).len);
    try testing.expectEqual(@as(i64, 0), try count_branch_events_raw(db, wf_held));

    // Recent workflow kept its run row and journal.
    var kept_rec = try subagents_db.run_get(db, gpa, wf_rec);
    defer if (kept_rec) |*r| r.deinit(gpa);
    try testing.expect(kept_rec != null);
    try testing.expectEqual(@as(usize, 1), (try journal.journal_load(db, arena, wf_rec)).len);
}

test "workflow cleanup B3: dirty rejected worktree is refused without data loss" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const child_id = "yw_child_b3_0001";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_id },
    );
    const branch = "ymir/yw_child_b3_0001";
    try make_worktree_commit(io, gpa, root, wt_path, branch, "committed.txt", "ok\n");

    // Add an untracked dirty file in the worktree.
    const dirty_file = try std.fs.path.join(arena, &.{ wt_path, "unsaved.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = dirty_file, .data = "precious work\n" });

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf_id = "yw_wf_b3_0000001";

    try created_paths.record(db, child_id, .worktree, wt_path, 10_000);
    try created_paths.record(db, child_id, .branch, branch, 10_000);
    try branch_ledger.record_run_end(db, child_id, branch, "sha_b3", 1, 50_000);
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        child_id,
        .rejected,
        "sup:s1",
        "rejected",
        50_000,
    ));

    var child = try make_child(child_id, wf_id, root, wt_path, branch, .done);
    defer child.deinit(gpa);
    try subagents_db.run_put(db, gpa, &child, "session:s1", null);

    const code =
        \\local r = cleanup{run="yw_child_b3_0001"}
        \\return (r.ok and "ok" or "refused") .. ":" .. tostring(r.reason)
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "b3-wf", root, code));
    const wf = s.actor.get(wf_idx);
    try testing.expectEqual(run_module.State.done, wf.state);
    try testing.expect(std.mem.startsWith(u8, wf.result, "refused:"));
    // Worktree and untracked file must still exist.
    try testing.expect(path_exists(io, dirty_file));
}

test "workflow cleanup B4: refuses kept-by-you, pending/waiting cleanup, and pending retry" {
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
    const wf_id = "yw_wf_b4_0000001";

    // 1. kept by you
    var c_kept = try make_child("yw_ch_b4_kept001", wf_id, root, "", "", .done);
    defer c_kept.deinit(gpa);
    c_kept.cleanup = .done;
    try c_kept.set(
        gpa,
        "cleanup_why",
        run_module.CleanupWhy.KEPT ++ ": its worktrees and branches stay",
    );
    try subagents_db.run_put(db, gpa, &c_kept, "session:s1", null);

    // 2. cleanup waiting
    var c_wait = try make_child("yw_ch_b4_wait001", wf_id, root, "", "", .done);
    defer c_wait.deinit(gpa);
    c_wait.cleanup = .waiting;
    try subagents_db.run_put(db, gpa, &c_wait, "session:s1", null);

    // 3. cleanup approved (pending pool job)
    var c_appr = try make_child("yw_ch_b4_appr001", wf_id, root, "", "", .done);
    defer c_appr.deinit(gpa);
    c_appr.cleanup = .approved;
    try subagents_db.run_put(db, gpa, &c_appr, "session:s1", null);

    // 4. retry pending
    var c_retry = try make_child("yw_ch_b4_rtry001", wf_id, root, "", "", .failed);
    defer c_retry.deinit(gpa);
    c_retry.retry_at = 200_000;
    try subagents_db.run_put(db, gpa, &c_retry, "session:s1", null);

    const code =
        \\local a = cleanup{run="yw_ch_b4_kept001"}
        \\local b = cleanup{run="yw_ch_b4_wait001"}
        \\local c = cleanup{run="yw_ch_b4_appr001"}
        \\local d = cleanup{run="yw_ch_b4_rtry001"}
        \\local ok = (a.ok and "1" or "0") .. (b.ok and "1" or "0") ..
        \\  (c.ok and "1" or "0") .. (d.ok and "1" or "0")
        \\return ok .. "|" .. a.reason .. "|" .. b.reason .. "|" .. c.reason .. "|" .. d.reason
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "b4-wf", root, code));
    const wf = s.actor.get(wf_idx);
    try testing.expectEqual(run_module.State.done, wf.state);
    try testing.expectEqualStrings(
        "0000|" ++
            "cleanup refused: child run was kept by user|" ++
            "cleanup refused: child cleanup is already pending or waiting|" ++
            "cleanup refused: child cleanup is already pending or waiting|" ++
            "cleanup refused: child run has a retry pending",
        wf.result,
    );
}

test "workflow cleanup B5: db-loaded child keeps session and orchestrator columns" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const child_id = "yw_child_b5_0001";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_id },
    );
    const branch = "ymir/yw_child_b5_0001";
    try make_worktree_commit(io, gpa, root, wt_path, branch, "b5.txt", "ok\n");
    try git_run(io, gpa, root, &.{ "merge", "--ff-only", branch });

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf_id = "yw_wf_b5_0000001";

    try created_paths.record(db, child_id, .worktree, wt_path, 10_000);
    try created_paths.record(db, child_id, .branch, branch, 10_000);
    var child = try make_child(child_id, wf_id, root, wt_path, branch, .done);
    defer child.deinit(gpa);
    try subagents_db.run_put(db, gpa, &child, "session:keep_me", null);

    const code =
        \\local r = cleanup{run="yw_child_b5_0001"}
        \\if not r.ok then error("cleanup failed: " .. tostring(r.reason)) end
        \\return "ok"
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:keep_me", "b5-wf", root, code));
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);

    var stmt = try db.prepare("SELECT session FROM run WHERE id = ?1");
    defer stmt.finalize();
    try stmt.bind_text(1, child_id);
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("session:keep_me", stmt.column_text(0));
}

test "workflow cleanup N1: rebuild_worktree refuses existing target and outside-worktrees path" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const child_id = "yw_child_n1_0001";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_id },
    );
    const branch = "ymir/yw_child_n1_0001";
    try make_worktree_commit(io, gpa, root, wt_path, branch, "n1.txt", "ok\n");

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    try branch_ledger.record_run_end(db, child_id, branch, "sha_n1", 1, 50_000);

    // 1. Existing target_path inside worktrees dir must fail with TargetExists.
    try testing.expectError(
        error.TargetExists,
        workflow_cleanup.rebuild_worktree(db, io, arena, root, child_id, wt_path, 100_000),
    );

    // 2. Remove original worktree so branch is free, then try rebuilding outside worktrees dir.
    try git_run(io, gpa, root, &.{ "worktree", "remove", wt_path });
    const outside_path = try std.fs.path.join(arena, &.{ root, "escaped_wt" });
    try testing.expectError(
        error.InvalidTarget,
        workflow_cleanup.rebuild_worktree(db, io, arena, root, child_id, outside_path, 100_000),
    );
    try testing.expect(!path_exists(io, outside_path));

    // 3. Traversal with `..` out of worktrees dir must also fail with InvalidTarget.
    const traversal_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", "..", "escaped_2" },
    );
    try testing.expectError(
        error.InvalidTarget,
        workflow_cleanup.rebuild_worktree(db, io, arena, root, child_id, traversal_path, 100_000),
    );
}

test "workflow cleanup N2: scratch deleteTree confined to run scratch root" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const child_id = "yw_child_n2_0001";
    const inside_scratch = try paths.run_file(arena, .native, root, .scratch, child_id);
    const outside_dir = try std.fs.path.join(arena, &.{ root, "outside_scratch" });
    try Io.Dir.cwd().createDirPath(io, inside_scratch);
    try Io.Dir.cwd().createDirPath(io, outside_dir);
    const outside_file = try std.fs.path.join(arena, &.{ outside_dir, "stay.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = outside_file, .data = "must stay" });

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf_id = "yw_wf_n2_0000001";

    try created_paths.record(db, child_id, .scratch, inside_scratch, 10_000);
    try created_paths.record(db, child_id, .scratch, outside_dir, 10_000);
    var child = try make_child(child_id, wf_id, root, "", "", .done);
    defer child.deinit(gpa);
    try subagents_db.run_put(db, gpa, &child, "session:s1", null);

    const code =
        \\local r = cleanup{run="yw_child_n2_0001"}
        \\if not r.ok then error("cleanup failed: " .. tostring(r.reason)) end
        \\return tostring(#r.removed) .. ":" .. tostring(#r.kept)
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "n2-wf", root, code));
    const wf = s.actor.get(wf_idx);
    try testing.expectEqual(run_module.State.done, wf.state);
    try testing.expectEqualStrings("1:1", wf.result);
    try testing.expect(!path_exists(io, inside_scratch));
    try testing.expect(path_exists(io, outside_file));
}

test "workflow cleanup N4: refuses non-child and held_for_user child" {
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
    const wf_id = "yw_wf_n4_0000001";

    // 1. Run owned by a different parent.
    var other = try make_child("yw_ch_n4_othr001", "yw_other_parent1", root, "", "", .done);
    defer other.deinit(gpa);
    try subagents_db.run_put(db, gpa, &other, "session:s1", null);

    // 2. Child with held_for_user disposition.
    var held = try make_child("yw_ch_n4_held001", wf_id, root, "", "ymir/held_n4", .done);
    defer held.deinit(gpa);
    try subagents_db.run_put(db, gpa, &held, "session:s1", null);
    try branch_ledger.record_run_end(db, "yw_ch_n4_held001", "ymir/held_n4", "sha_n4", 1, 50_000);
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_ch_n4_held001",
        .held_for_user,
        "user",
        "keep",
        50_000,
    ));

    const code =
        \\local a = cleanup{run="yw_ch_n4_othr001"}
        \\local b = cleanup{run="yw_ch_n4_held001"}
        \\return (a.ok and "ok" or a.reason) .. "|" .. (b.ok and "ok" or b.reason)
    ;
    var s = rig.scheduler(4);
    defer s.deinit();
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "n4-wf", root, code));
    const wf = s.actor.get(wf_idx);
    try testing.expectEqual(run_module.State.done, wf.state);
    const expected = workflow_cleanup.REFUSE_NOT_CHILD ++ "|" ++ workflow_cleanup.REFUSE_HELD;
    try testing.expectEqualStrings(expected, wf.result);
}

test "workflow retention N7: list_events filters out workflow_step rows" {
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
    try branch_ledger.ensure(db);

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const at_40d = now_ms - 40 * std.time.ms_per_day;

    const wf_id = "yw_wf_n7_0000001";
    var r = try make_workflow(wf_id, "session:s1", "n7-wf", root, "return 'ok'");
    defer r.deinit(gpa);
    r.state = .done;
    r.ended_ms = at_40d;
    r.told = true;
    try subagents_db.run_put(db, gpa, &r, "session:s1", null);
    const s1 = try journal.journal_begin(db, wf_id, .start, "{\"task\":\"a\"}", at_40d);
    try journal.journal_end(db, s1, .{ .done = "{\"run\":\"yw_c1\"}" }, at_40d + 10);
    var mail_stmt = try db.prepare(
        \\INSERT INTO mail (recipient, sender, run, kind, text, at, delivered, read, failed)
        \\ VALUES ('session:s1', 'ymir', ?1, 'child_end', 'done', ?2, ?2, 1, '')
    );
    defer mail_stmt.finalize();
    try mail_stmt.bind_text(1, wf_id);
    try mail_stmt.bind_int(2, at_40d);
    _ = try mail_stmt.step();

    var actor: Actor = .init(gpa, .{});
    defer actor.deinit();
    _ = try lifetime.purge(db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = now_ms,
        .folders = .{ .io = io, .root = root },
        .retention_days = 30,
    });

    // Workflow prune event exists in branch_event, but list_events must NOT expose it as a branch.
    try testing.expectEqual(@as(i64, 1), try count_branch_events_raw(db, wf_id));
    const branch_events = try branch_ledger.list_events(db, arena, null);
    for (branch_events) |ev| {
        try testing.expect(!std.mem.eql(u8, ev.branch, branch_ledger.WORKFLOW_EVENT_BRANCH));
    }
    const wf_events = try branch_ledger.list_workflow_events(db, arena, wf_id);
    try testing.expectEqual(@as(usize, 1), wf_events.len);
    try testing.expectEqualStrings(branch_ledger.WORKFLOW_EVENT_BRANCH, wf_events[0].branch);
}

test "workflow cleanup B6: cleans actor-ended child and refuses approved/NEEDS_YOU" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const wf_id = "yw_wf_b6_0000001";
    const child_phys = "yw_ch_b6_phys001";
    const wt_phys = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_phys },
    );
    const br_phys = "ymir/yw_ch_b6_phys001";
    try make_worktree_commit(io, gpa, root, wt_phys, br_phys, "phys.txt", "ok\n");
    try git_run(io, gpa, root, &.{ "merge", "--ff-only", br_phys });

    const child_waits = "yw_ch_b6_wait001";
    const wt_waits = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_waits },
    );
    const br_waits = "ymir/yw_ch_b6_wait001";
    try make_worktree_commit(io, gpa, root, wt_waits, br_waits, "waits.txt", "ok\n");
    try git_run(io, gpa, root, &.{ "merge", "--ff-only", br_waits });

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const now_ms: i64 = 100_000;

    try created_paths.record(db, child_phys, .worktree, wt_phys, now_ms);
    try created_paths.record(db, child_phys, .branch, br_phys, now_ms);
    try created_paths.record(db, child_waits, .worktree, wt_waits, now_ms);
    try created_paths.record(db, child_waits, .branch, br_waits, now_ms);

    var s = rig.scheduler(4);
    defer s.deinit();

    // 1. Real actor-ended child: actor.end sets cleanup = .waiting and cleanup_why = PHYSICAL.
    const c_phys_idx = try s.start(
        try make_child(child_phys, wf_id, root, wt_phys, br_phys, .running),
    );
    try s.send(.{ .report = .{ .run = c_phys_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = c_phys_idx, .end = .{ .done = "done" } } });
    const c_phys = s.actor.get(c_phys_idx);
    try testing.expectEqual(run_module.Cleanup.waiting, c_phys.cleanup);
    try testing.expectEqualStrings(run_module.CleanupWhy.PHYSICAL, c_phys.cleanup_why);

    // 2. Child with cleanup = .waiting and cleanup_why = WAITS.
    const c_waits_idx = try s.start(
        try make_child(child_waits, wf_id, root, wt_waits, br_waits, .running),
    );
    try s.send(.{ .report = .{ .run = c_waits_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = c_waits_idx, .end = .{ .done = "done" } } });
    try s.actor.get(c_waits_idx).set(
        gpa,
        "cleanup_why",
        run_module.CleanupWhy.WAITS ++ "waiting for parent",
    );

    // 3. Child with cleanup = .approved (job in flight) must still refuse.
    var c_appr = try make_child("yw_ch_b6_appr001", wf_id, root, "", "", .done);
    defer c_appr.deinit(gpa);
    c_appr.cleanup = .approved;
    try c_appr.set(gpa, "cleanup_why", run_module.CleanupWhy.APPROVED);
    try subagents_db.run_put(db, gpa, &c_appr, "session:s1", null);

    // 4. Child with cleanup = .waiting and NEEDS_YOU (person decides) must still refuse.
    var c_needs = try make_child("yw_ch_b6_need001", wf_id, root, "", "", .done);
    defer c_needs.deinit(gpa);
    c_needs.cleanup = .waiting;
    try c_needs.set(gpa, "cleanup_why", run_module.CleanupWhy.NEEDS_YOU ++ "unmerged");
    try subagents_db.run_put(db, gpa, &c_needs, "session:s1", null);

    const code =
        \\local p = cleanup{run="yw_ch_b6_phys001"}
        \\local w = cleanup{run="yw_ch_b6_wait001"}
        \\local a = cleanup{run="yw_ch_b6_appr001"}
        \\local n = cleanup{run="yw_ch_b6_need001"}
        \\local ok = (p.ok and "1" or "0") .. (w.ok and "1" or "0") ..
        \\  (a.ok and "1" or "0") .. (n.ok and "1" or "0")
        \\return ok .. "|" .. a.reason .. "|" .. n.reason
    ;
    const wf_idx = try s.start(try make_workflow(wf_id, "session:s1", "b6-wf", root, code));
    const wf = s.actor.get(wf_idx);
    try testing.expectEqual(run_module.State.done, wf.state);
    try testing.expectEqualStrings(
        "1100|" ++
            "cleanup refused: child cleanup is already pending or waiting|" ++
            "cleanup refused: child cleanup is already pending or waiting",
        wf.result,
    );
    try testing.expect(!path_exists(io, wt_phys));
    try testing.expect(!path_exists(io, wt_waits));
    try testing.expectEqual(run_module.Cleanup.deleted, s.actor.get(c_phys_idx).cleanup);
    try testing.expectEqualStrings("", s.actor.get(c_phys_idx).wt_path);
    try testing.expectEqual(run_module.Cleanup.deleted, s.actor.get(c_waits_idx).cleanup);
    try testing.expectEqualStrings("", s.actor.get(c_waits_idx).wt_path);
}

test "run_summary: merged lane cleanup saves stats, archives folder, removes tree and run" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    var db_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_buf, "{s}/project.db", .{root}, 0);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    const child_id = "yw_s7_merged_0001";
    const branch = "ymir/yw_s7_merged_0001";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_id },
    );
    try make_worktree_commit(io, gpa, root, wt_path, branch, "feature.zig", "// merged\n");

    // Merge the branch into main so cleanup is eligible.
    try git_run(io, gpa, root, &.{ "merge", "--no-ff", branch, "-m", "Merge S7 lane" });

    // Create durable logs in BOTH the project run folder and the worktree run folder.
    const proj_run_dir = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "runs", child_id },
    );
    try Io.Dir.cwd().createDirPath(io, proj_run_dir);
    const proj_log = try std.fs.path.join(arena, &.{ proj_run_dir, "events.log" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = proj_log, .data = "turn 1 ok\n" });

    const wt_run_dir = try std.fs.path.join(
        arena,
        &.{ wt_path, ".ymir", "local", "runs", child_id },
    );
    try Io.Dir.cwd().createDirPath(io, wt_run_dir);
    const wt_art = try std.fs.path.join(arena, &.{ wt_run_dir, "report.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = wt_art, .data = "verified green\n" });

    // Record the run row and created_paths.
    const child_run: Run = .{
        .id = child_id,
        .parent = "sup:s1",
        .name = "s7-merged",
        .cwd = wt_path,
        .task = "Implement feature",
        .kind = .code,
        .role = .subagent,
        .model = "test/model-1",
        .worktree = true,
        .worktree_base = "main",
        .wt_path = wt_path,
        .wt_branch = branch,
        .wt_base = "main",
        .wt_tip = "111222333",
        .state = .done,
        .cause = .done,
        .report = .pass,
        .created_ms = 1_000,
        .started_ms = 2_000,
        .ended_ms = 22_000,
        .active_ms = 16_000,
        .turns = 11,
        .input = 4_000,
        .output = 800,
        .cache_read = 1_200,
        .cache_write = 300,
        .cost_reported = 0.25,
    };
    try subagents_db.run_put(db, gpa, &child_run, "s1", "done");
    try created_paths.record(db, child_id, .worktree, wt_path, 1_000);
    try created_paths.record(db, child_id, .branch, branch, 1_000);

    const res = try workflow_cleanup.cleanup_merged_lane(arena, .{
        .db = db,
        .io = io,
        .project_root = root,
        .project_id = "proj-s7",
        .run_id = child_id,
        .now_ms = 30_000,
        .stats = .{
            .kind = .code,
            .strategy_name = "lane",
            .source = .trial,
            .turns = 11,
            .stall_ms = 6_000,
            .landed_commit = "999888777",
            .verdicts_json = "[{\"verdict\":\"approve\"}]",
        },
    });
    try testing.expectEqual(workflow_cleanup.MergedLaneOutcome.cleaned, res.outcome);
    try testing.expect(res.summary_written);
    try testing.expect(res.worktree_removed);
    try testing.expect(res.branch_removed);
    try testing.expect(res.run_row_removed);
    try testing.expectEqual(@as(u32, 2), res.archived_files);

    // 1. run_summary stats row exists with all S7 fields.
    const saved = (try run_summary.get(db, arena, child_id)).?;
    try testing.expectEqual(run_module.TaskKind.code, saved.kind);
    try testing.expectEqualStrings("lane", saved.strategy_name);
    const strategy_mod = @import("../subagent/strategy.zig");
    try testing.expectEqual(strategy_mod.ResolutionSource.trial, saved.source);
    try testing.expectEqual(@as(u32, 11), saved.turns);
    try testing.expectEqual(@as(i64, 6_000), saved.stall_ms);
    try testing.expectEqual(@as(?bool, null), saved.false_pass);
    try testing.expectEqualStrings("999888777", saved.landed_commit);

    // 2. Ephemeral run row and worktree are removed.
    try testing.expect((try subagents_db.run_get(db, gpa, child_id)) == null);
    try testing.expect(!path_exists(io, wt_path));
    try testing.expect(!try git_branch_exists(io, gpa, root, branch));

    // 3. Archived run folder copy exists with both project logs and worktree output.
    const archived_log = try std.fs.path.join(arena, &.{ res.archive_path, "events.log" });
    const archived_out = try std.fs.path.join(arena, &.{ res.archive_path, "out", "report.txt" });
    try testing.expect(path_exists(io, archived_log));
    try testing.expect(path_exists(io, archived_out));
}

test "run_summary: unmerged lane cleanup keeps worktree and run row intact" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    var db_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_buf, "{s}/project.db", .{root}, 0);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    const child_id = "yw_s7_unmerged_0001";
    const branch = "ymir/yw_s7_unmerged_0001";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", child_id },
    );
    try make_worktree_commit(io, gpa, root, wt_path, branch, "unmerged.zig", "// keep me\n");

    const child_run: Run = .{
        .id = child_id,
        .parent = "sup:s1",
        .name = "s7-unmerged",
        .cwd = wt_path,
        .task = "Unmerged work",
        .kind = .fix,
        .role = .subagent,
        .worktree = true,
        .worktree_base = "main",
        .wt_path = wt_path,
        .wt_branch = branch,
        .wt_base = "main",
        .state = .done,
        .cause = .done,
        .report = .pass,
    };
    try subagents_db.run_put(db, gpa, &child_run, "s1", "done");
    try created_paths.record(db, child_id, .worktree, wt_path, 1_000);
    try created_paths.record(db, child_id, .branch, branch, 1_000);

    const res = try workflow_cleanup.cleanup_merged_lane(arena, .{
        .db = db,
        .io = io,
        .project_root = root,
        .project_id = "proj-s7",
        .run_id = child_id,
        .now_ms = 10_000,
        .stats = .{ .kind = .fix, .strategy_name = "lane" },
    });
    try testing.expectEqual(workflow_cleanup.MergedLaneOutcome.kept_unmerged, res.outcome);
    try testing.expect(!res.summary_written);
    try testing.expect(!res.worktree_removed);
    try testing.expect(!res.run_row_removed);

    // Worktree, branch, and run row remain intact; no run_summary row was prematurely written.
    try testing.expect(path_exists(io, wt_path));
    try testing.expect(try git_branch_exists(io, gpa, root, branch));
    var still_there = (try subagents_db.run_get(db, gpa, child_id)).?;
    defer still_there.deinit(gpa);
    try testing.expect((try run_summary.get(db, arena, child_id)) == null);
}

test "run_summary: detached HEAD unmerged worktree and corrupt ledger fail closed" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    var db_buf: [512]u8 = undefined;
    const db_path = try std.mem.printSentinel(&db_buf, "{s}/project.db", .{root}, 0);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    // 1. Detached HEAD worktree with an unmerged commit MUST NOT skip the merge check.
    const detached_id = "yw_s7_detached_01";
    const wt_path = try std.fs.path.join(
        arena,
        &.{ root, ".ymir", "local", "worktrees", detached_id },
    );
    const tmp_branch = "ymir/tmp_detach_seed";
    try make_worktree_commit(io, gpa, root, wt_path, tmp_branch, "detached.zig", "// keep\n");
    try git_run(io, gpa, wt_path, &.{ "checkout", "--detach", "HEAD" });
    try git_run(io, gpa, root, &.{ "branch", "-D", tmp_branch });

    const detached_run: Run = .{
        .id = detached_id,
        .parent = "sup:s1",
        .name = "s7-detached",
        .cwd = wt_path,
        .task = "Detached unmerged work",
        .kind = .fix,
        .role = .subagent,
        .worktree = true,
        .worktree_base = "main",
        .wt_path = wt_path,
        .wt_branch = "",
        .wt_base = "main",
        .state = .done,
        .cause = .done,
        .report = .pass,
    };
    try subagents_db.run_put(db, gpa, &detached_run, "s1", "done");
    try created_paths.record(db, detached_id, .worktree, wt_path, 1_000);

    const detached_res = try workflow_cleanup.cleanup_merged_lane(arena, .{
        .db = db,
        .io = io,
        .project_root = root,
        .project_id = "proj-s7",
        .run_id = detached_id,
        .now_ms = 10_000,
    });
    try testing.expectEqual(workflow_cleanup.MergedLaneOutcome.kept_unmerged, detached_res.outcome);
    try testing.expect(path_exists(io, wt_path));
    var detached_row = (try subagents_db.run_get(db, gpa, detached_id)).?;
    defer detached_row.deinit(gpa);
    try testing.expect((try run_summary.get(db, arena, detached_id)) == null);

    // 2. Corrupt branch ledger table MUST fail closed (refuse cleanup, keep worktree and run).
    try db.exec("CREATE TABLE branch (broken INTEGER);");
    const corrupt_res = try workflow_cleanup.cleanup_merged_lane(arena, .{
        .db = db,
        .io = io,
        .project_root = root,
        .project_id = "proj-s7",
        .run_id = detached_id,
        .now_ms = 11_000,
    });
    try testing.expectEqual(workflow_cleanup.MergedLaneOutcome.refused, corrupt_res.outcome);
    try testing.expect(path_exists(io, wt_path));
    var still_present = (try subagents_db.run_get(db, gpa, detached_id)).?;
    defer still_present.deinit(gpa);
}

test "workflow cleanup: merged child names unowned open commitments and stays unchanged when none" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try init_git_repo(io, gpa, root);

    const c1 = "yw_child_cm_none";
    const wt1 = try std.fs.path.join(arena, &.{ root, ".ymir", "local", "worktrees", c1 });
    const br1 = "ymir/yw_child_cm_none";
    try make_worktree_commit(io, gpa, root, wt1, br1, "c1.txt", "one\n");
    try git_run(io, gpa, root, &.{ "merge", "--ff-only", br1 });

    const c2 = "yw_child_cm_some";
    const wt2 = try std.fs.path.join(arena, &.{ root, ".ymir", "local", "worktrees", c2 });
    const br2 = "ymir/yw_child_cm_some";
    try make_worktree_commit(io, gpa, root, wt2, br2, "c2.txt", "two\n");
    try git_run(io, gpa, root, &.{ "merge", "--ff-only", br2 });

    var rig = try Rig.init();
    defer rig.deinit();
    const db = rig.t.db;
    const wf1 = "yw_wf_cm_none001";
    const wf2 = "yw_wf_cm_some001";

    try created_paths.record(db, c1, .worktree, wt1, 10_000);
    try created_paths.record(db, c1, .branch, br1, 10_000);
    var r1 = try make_child(c1, wf1, root, wt1, br1, .done);
    defer r1.deinit(gpa);
    try subagents_db.run_put(db, gpa, &r1, "session:s1", null);

    var s = rig.scheduler(4);
    defer s.deinit();

    // Case 1: no unowned open commitments -> CleanupResponse has no `text` field.
    const code1 =
        \\local a = cleanup{run="yw_child_cm_none"}
        \\if not a.ok then error("c1 failed: " .. tostring(a.reason)) end
        \\if a.text ~= nil then error("unexpected text: " .. tostring(a.text)) end
        \\return "unchanged"
    ;
    const idx1 = try s.start(try make_workflow(wf1, "session:s1", "cm-none", root, code1));
    try testing.expectEqual(run_module.State.done, s.actor.get(idx1).state);
    const steps1 = try journal.journal_load(db, arena, wf1);
    try testing.expectEqual(@as(usize, 1), steps1.len);
    try testing.expect(std.mem.find(u8, steps1[0].result.?, "\"text\"") == null);

    // Case 2: 2 unowned open commitments + 1 owned by c2 -> c2 response names the 2 unowned.
    _ = try commitments.add(db, .{
        .text = "Fix scroll gap",
        .kind = .fix,
        .source = .{ .decision = "queue.md" },
    }, 20_000);
    _ = try commitments.add(db, .{
        .text = "Wire bench arm",
        .kind = .bench,
        .source = .{ .decision = "queue.md" },
    }, 20_001);
    _ = try commitments.add(db, .{
        .text = "Child c2 task",
        .kind = .feature,
        .source = .{ .decision = "queue.md" },
        .run = c2,
    }, 20_002);

    try created_paths.record(db, c2, .worktree, wt2, 20_010);
    try created_paths.record(db, c2, .branch, br2, 20_010);
    var r2 = try make_child(c2, wf2, root, wt2, br2, .done);
    defer r2.deinit(gpa);
    try subagents_db.run_put(db, gpa, &r2, "session:s1", null);

    const code2 =
        \\local b = cleanup{run="yw_child_cm_some"}
        \\if not b.ok then error("c2 failed: " .. tostring(b.reason)) end
        \\local want = "open unowned commitments (2): #1 Fix scroll gap, #2 Wire bench arm"
        \\if b.text ~= want then error("got: " .. tostring(b.text)) end
        \\return "listed"
    ;
    const idx2 = try s.start(try make_workflow(wf2, "session:s1", "cm-some", root, code2));
    try testing.expectEqual(run_module.State.done, s.actor.get(idx2).state);
    const steps2 = try journal.journal_load(db, arena, wf2);
    try testing.expectEqual(@as(usize, 1), steps2.len);
    try testing.expect(std.mem.find(
        u8,
        steps2[0].result.?,
        "open unowned commitments (2): #1 Fix scroll gap, #2 Wire bench arm",
    ) != null);
}
