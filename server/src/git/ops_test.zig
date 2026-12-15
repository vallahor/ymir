//! Tests of the git verbs that need only the public declarations of ops.zig.

const std = @import("std");
const testing = std.testing;
const ops = @import("ops.zig");
const Alias = ops.Alias;

fn has(fields: []const []const u8, name: []const u8) bool {
    for (fields) |field| {
        if (std.mem.eql(u8, field, name)) return true;
    }
    return false;
}

test "git ops: an alias stands for a field that the verb has, and is no field itself" {
    var taken: u32 = 0;
    for (std.enums.values(ops.Verb)) |verb| {
        const fields = verb.allowed_fields();
        for (std.enums.values(Alias)) |alias| {
            const target = alias.target(verb) orelse continue;
            errdefer std.debug.print("git.{t}: {t}\n", .{ verb, alias });
            try testing.expect(has(fields, @tagName(target.field())));
            try testing.expect(!has(fields, @tagName(alias)));
            taken += 1;
        }
    }
    // 7 limit (n), 1 limit (max_count), 25 dir (cwd), 9 paths (path), 11 paths/path (file),
    // 3 ref (rev), 5 rev (ref), 4 onto/source (ref/rev on rebase/restore), 3 abort, 1 ff_only,
    // 2 skip, 1 branch (merge), 4 hunks (patch/full on diff/show), 2 staged (cached),
    // 2 names (name_only on diff/show), 4 message (m), 1 grep (search),
    // 2 since/until (after/before), 3 reset modes (soft/mixed/hard),
    // 3 push modes (force_with_lease/delete/tags), 2 merge modes (no_ff/squash),
    // 3 continue (merge/rebase/cherry_pick), 3 u (push/add/stash), 2 w (diff/blame),
    // 1 S (log) -> 104.
    try testing.expectEqual(104, taken);
    try testing.expectEqual(Alias.Target{ .value = .limit }, Alias.n.target(.log).?);
    try testing.expectEqual(Alias.Target{ .value = .grep }, Alias.search.target(.log).?);
    try testing.expectEqual(Alias.Target{ .value = .staged }, Alias.cached.target(.diff).?);
    try testing.expectEqual(Alias.Target{ .value = .message }, Alias.m.target(.commit).?);
    try testing.expectEqual(Alias.Target{ .value = .ref }, Alias.rev.target(.rev_parse).?);
    try testing.expectEqual(Alias.Target{ .value = .rev }, Alias.ref.target(.show).?);
    try testing.expectEqual(Alias.Target{ .value = .dir }, Alias.cwd.target(.status).?);
    try testing.expectEqual(Alias.Target{ .value = .paths }, Alias.path.target(.status).?);
    try testing.expectEqual(Alias.Target{ .value = .names }, Alias.name_only.target(.show).?);
    try testing.expectEqual(Alias.Target{ .value = .set_upstream }, Alias.u.target(.push).?);
    try testing.expectEqual(Alias.Target{ .value = .update }, Alias.u.target(.add).?);
    try testing.expectEqual(Alias.Target{ .value = .include_untracked }, Alias.u.target(.stash).?);
    try testing.expectEqual(Alias.Target{ .value = .ignore_space }, Alias.w.target(.diff).?);
    try testing.expectEqual(Alias.Target{ .value = .ignore_space }, Alias.w.target(.blame).?);
    try testing.expectEqual(Alias.Target{ .value = .pickaxe }, Alias.S.target(.log).?);
    try testing.expectEqual(Alias.Target.mode, Alias.abort.target(.merge).?);
    try testing.expectEqual(Alias.Target.mode, Alias.ff_only.target(.merge).?);
    try testing.expectEqual(Alias.Target.mode, Alias.no_ff.target(.merge).?);
    try testing.expectEqual(Alias.Target.mode, Alias.squash.target(.merge).?);
    try testing.expectEqual(Alias.Target.mode, Alias.@"continue".target(.merge).?);
    try testing.expectEqual(Alias.Target.mode, Alias.@"continue".target(.rebase).?);
    try testing.expectEqual(Alias.Target.mode, Alias.@"continue".target(.cherry_pick).?);
    try testing.expectEqual(Alias.Target.mode, Alias.skip.target(.rebase).?);
    try testing.expectEqual(Alias.Target.mode, Alias.soft.target(.reset).?);
    try testing.expectEqual(Alias.Target.mode, Alias.mixed.target(.reset).?);
    try testing.expectEqual(Alias.Target.mode, Alias.hard.target(.reset).?);
    try testing.expectEqual(Alias.Target.mode, Alias.force_with_lease.target(.push).?);
    try testing.expectEqual(Alias.Target.mode, Alias.delete.target(.push).?);
    try testing.expectEqual(Alias.Target.mode, Alias.tags.target(.push).?);
    // A verb with neither a count, commit, nor mode takes only cwd and path.
    for ([_]Alias{ .n, .rev, .ref, .abort, .ff_only, .skip }) |alias| {
        try testing.expectEqual(null, alias.target(.status));
    }
    // Each mode that the flag names is a mode of its verb.
    try testing.expect(std.meta.stringToEnum(ops.MergeMode, @tagName(Alias.abort)) != null);
    try testing.expect(std.meta.stringToEnum(ops.MergeMode, @tagName(Alias.ff_only)) != null);
    try testing.expect(std.meta.stringToEnum(ops.MergeMode, @tagName(Alias.no_ff)) != null);
    try testing.expect(std.meta.stringToEnum(ops.MergeMode, @tagName(Alias.squash)) != null);
    try testing.expect(std.meta.stringToEnum(ops.MergeMode, @tagName(Alias.@"continue")) != null);
    try testing.expect(std.meta.stringToEnum(ops.CherryPickMode, @tagName(Alias.abort)) != null);
    try testing.expect(std.meta.stringToEnum(ops.CherryPickMode, @tagName(Alias.skip)) != null);
    try testing.expect(
        std.meta.stringToEnum(ops.CherryPickMode, @tagName(Alias.@"continue")) != null,
    );
    try testing.expect(std.meta.stringToEnum(ops.RebaseMode, @tagName(Alias.abort)) != null);
    try testing.expect(std.meta.stringToEnum(ops.RebaseMode, @tagName(Alias.skip)) != null);
    try testing.expect(std.meta.stringToEnum(ops.RebaseMode, @tagName(Alias.@"continue")) != null);
    try testing.expect(std.meta.stringToEnum(ops.ResetMode, @tagName(Alias.soft)) != null);
    try testing.expect(std.meta.stringToEnum(ops.ResetMode, @tagName(Alias.mixed)) != null);
    try testing.expect(std.meta.stringToEnum(ops.ResetMode, @tagName(Alias.hard)) != null);
    try testing.expect(
        std.meta.stringToEnum(ops.PushMode, @tagName(Alias.force_with_lease)) != null,
    );
    try testing.expect(std.meta.stringToEnum(ops.PushMode, @tagName(Alias.delete)) != null);
    try testing.expect(std.meta.stringToEnum(ops.PushMode, @tagName(Alias.tags)) != null);
}

test "git ops: extended Alias maps cwd, path, ff_only, skip, and ref/rev on rebase/restore" {
    for (std.enums.values(ops.Verb)) |verb| {
        const t = Alias.cwd.target(verb) orelse return error.TestExpectedEqual;
        try testing.expectEqual(Alias.Field.dir, t.field());
    }
    for ([_]ops.Verb{ .status, .diff, .log, .add, .commit, .stash, .restore, .reset, .rm }) |v| {
        const t = Alias.path.target(v) orelse return error.TestExpectedEqual;
        try testing.expectEqual(Alias.Field.paths, t.field());
    }
    try testing.expectEqual(@as(?Alias.Target, null), Alias.path.target(.show));
    try testing.expectEqual(@as(?Alias.Target, null), Alias.path.target(.blame));
    try testing.expectEqual(Alias.Target.mode, Alias.ff_only.target(.merge).?);
    try testing.expectEqual(@as(?Alias.Target, null), Alias.ff_only.target(.pull));
    try testing.expectEqual(Alias.Target.mode, Alias.skip.target(.cherry_pick).?);
    try testing.expectEqual(Alias.Target.mode, Alias.skip.target(.rebase).?);
    try testing.expectEqual(@as(?Alias.Target, null), Alias.skip.target(.merge));
    try testing.expectEqual(Alias.Field.onto, Alias.ref.target(.rebase).?.field());
    try testing.expectEqual(Alias.Field.onto, Alias.rev.target(.rebase).?.field());
    try testing.expectEqual(Alias.Field.source, Alias.ref.target(.restore).?.field());
    try testing.expectEqual(Alias.Field.source, Alias.rev.target(.restore).?.field());
}

test "git ops: git.log supports grep, author, since, until, and stat filters" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const plan = switch (try ops.validate(arena, .{
        .verb = .log,
        .limit = 10,
        .grep = "bench",
        .author = "alice",
        .since = "2026-12-01",
        .until = "2026-12-14",
        .stat = true,
    })) {
        .ok => |p| p,
        .err => |why| {
            std.debug.print("unexpected err: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
    };
    try testing.expect(has(plan.argv, "--stat"));
    try testing.expect(has(plan.argv, "--grep=bench"));
    try testing.expect(has(plan.argv, "--author=alice"));
    try testing.expect(has(plan.argv, "--since=2026-12-01"));
    try testing.expect(has(plan.argv, "--until=2026-12-14"));

    // Control characters in grep are rejected.
    const bad = try ops.validate(arena, .{ .verb = .log, .grep = "bad\nline" });
    try testing.expect(bad == .err);
}

test "git ops: git.add rejects CLI flags in paths and names the matching boolean field" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bad_all = try ops.validate(arena, .{ .verb = .add, .paths = &.{"-A"} });
    try testing.expect(bad_all == .err);
    try testing.expect(std.mem.find(u8, bad_all.err, "all=true") != null);

    const bad_upd = try ops.validate(arena, .{ .verb = .add, .paths = &.{"--update"} });
    try testing.expect(bad_upd == .err);
    try testing.expect(std.mem.find(u8, bad_upd.err, "update=true") != null);

    const bad_ita = try ops.validate(arena, .{ .verb = .add, .paths = &.{"-N"} });
    try testing.expect(bad_ita == .err);
    try testing.expect(std.mem.find(u8, bad_ita.err, "intent_to_add=true") != null);
}

fn expect_ok(arena: std.mem.Allocator, in: ops.Input) !ops.Plan {
    return switch (try ops.validate(arena, in)) {
        .ok => |p| p,
        .err => |why| {
            std.debug.print("unexpected err for git.{s}: {s}\n", .{ in.verb.name(), why });
            return error.TestUnexpectedResult;
        },
    };
}

test "git ops: flags normalize into typed fields across verbs including compound flags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Compound branch -D sets action=delete and force=true.
    const br_del = try expect_ok(arena, .{
        .verb = .branch,
        .name = "old",
        .flags = &.{"-D"},
    });
    try testing.expectEqualStrings("branch.delete", br_del.action);
    try testing.expect(has(br_del.argv, "-D"));
    try testing.expectEqualStrings("branch.delete", br_del.policy.git_target.?);

    // Compound branch -M sets action=rename and force=true.
    const br_mv = try expect_ok(arena, .{
        .verb = .branch,
        .name = "old",
        .new_name = "new",
        .flags = &.{"-M"},
    });
    try testing.expectEqualStrings("branch.rename", br_mv.action);
    try testing.expect(has(br_mv.argv, "-M"));

    // status flags: -uall and --ignored.
    const st = try expect_ok(arena, .{
        .verb = .status,
        .flags = &.{ "-uall", "--ignored" },
    });
    try testing.expect(has(st.argv, "--untracked-files=all"));
    try testing.expect(has(st.argv, "--ignored"));

    // diff flags: --cached, -w, -p.
    const df = try expect_ok(arena, .{
        .verb = .diff,
        .flags = &.{ "--cached", "-w", "-p" },
    });
    try testing.expect(has(df.argv, "--cached"));
    try testing.expect(has(df.argv, "-w"));
    try testing.expect(has(df.argv, "-p"));

    // reset --hard sets mode=hard and policy hard_lock.
    const rst = try expect_ok(arena, .{
        .verb = .reset,
        .ref = "HEAD~1",
        .flags = &.{"--hard"},
    });
    try testing.expectEqualStrings("reset.hard", rst.action);
    try testing.expect(has(rst.argv, "--hard"));
    try testing.expectEqualStrings("git reset --hard", rst.policy.hard_lock.?);

    // push --force-with-lease and -u.
    const psh = try expect_ok(arena, .{
        .verb = .push,
        .remote = "origin",
        .refspec = "main",
        .flags = &.{ "--force-with-lease", "-u" },
    });
    try testing.expectEqualStrings("push.force_with_lease", psh.action);
    try testing.expect(has(psh.argv, "--force-with-lease"));
    try testing.expect(has(psh.argv, "--set-upstream"));
    try testing.expect(psh.policy.hard_lock != null);

    // stash push -u -k -S.
    const sth = try expect_ok(arena, .{
        .verb = .stash,
        .action = "push",
        .flags = &.{ "-u", "-k", "-S" },
    });
    try testing.expect(has(sth.argv, "--include-untracked"));
    try testing.expect(has(sth.argv, "--keep-index"));
    try testing.expect(has(sth.argv, "--staged"));
}

test "git ops: flags refuse push --force, value flags, unknown flags, and conflicts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // push -f and --force are explicitly refused with force_with_lease guidance.
    for ([_][]const u8{ "-f", "--force" }) |flag| {
        const res = try ops.validate(arena, .{
            .verb = .push,
            .remote = "origin",
            .flags = &.{flag},
        });
        try testing.expect(res == .err);
        try testing.expect(std.mem.find(u8, res.err, "force_with_lease") != null);
    }

    // Value-requiring flags direct callers to the matching field.
    const need_msg = try ops.validate(arena, .{
        .verb = .commit,
        .flags = &.{"-m"},
    });
    try testing.expect(need_msg == .err);
    try testing.expect(std.mem.find(u8, need_msg.err, "message=") != null);

    const need_dir = try ops.validate(arena, .{
        .verb = .status,
        .flags = &.{"-C"},
    });
    try testing.expect(need_dir == .err);
    try testing.expect(std.mem.find(u8, need_dir.err, "dir=") != null);

    const need_pickaxe = try ops.validate(arena, .{
        .verb = .log,
        .flags = &.{"-S"},
    });
    try testing.expect(need_pickaxe == .err);
    try testing.expect(std.mem.find(u8, need_pickaxe.err, "pickaxe=") != null);

    // Unknown flag lists valid flags.
    const unk = try ops.validate(arena, .{
        .verb = .diff,
        .flags = &.{"--bogus-flag"},
    });
    try testing.expect(unk == .err);
    try testing.expect(std.mem.find(u8, unk.err, "unknown flag") != null);
    try testing.expect(std.mem.find(u8, unk.err, "--staged") != null);

    // Verb with no flags rejects flags clearly.
    const no_flags = try ops.validate(arena, .{
        .verb = .tags,
        .flags = &.{"--all"},
    });
    try testing.expect(no_flags == .err);
    try testing.expect(std.mem.find(u8, no_flags.err, "no flags") != null);

    // Conflicting modes, actions, and untracked values are rejected.
    const conflict_modes = try ops.validate(arena, .{
        .verb = .reset,
        .flags = &.{ "--soft", "--hard" },
    });
    try testing.expect(conflict_modes == .err);
    try testing.expect(std.mem.find(u8, conflict_modes.err, "conflicting mode") != null);

    const conflict_mode_field = try ops.validate(arena, .{
        .verb = .reset,
        .mode = "soft",
        .flags = &.{"--hard"},
    });
    try testing.expect(conflict_mode_field == .err);
    try testing.expect(std.mem.find(u8, conflict_mode_field.err, "conflicting mode") != null);

    const conflict_action = try ops.validate(arena, .{
        .verb = .branch,
        .action = "delete",
        .flags = &.{"-m"},
    });
    try testing.expect(conflict_action == .err);
    try testing.expect(std.mem.find(u8, conflict_action.err, "conflicting action") != null);

    const conflict_untracked = try ops.validate(arena, .{
        .verb = .status,
        .untracked = "all",
        .flags = &.{"-uno"},
    });
    try testing.expect(conflict_untracked == .err);
    try testing.expect(std.mem.find(u8, conflict_untracked.err, "conflicting untracked") != null);
}

test "git ops: classify_policy resolves flags and hard-locks commit --no-verify" {
    // Direct no_verify=true on commit triggers hard lock.
    const direct_nv = ops.classify_policy(.{
        .verb = .commit,
        .no_verify = true,
    });
    try testing.expect(direct_nv.mutating);
    try testing.expectEqualStrings("git commit --no-verify", direct_nv.exec_target);
    try testing.expectEqualStrings("commit.no_verify", direct_nv.git_target.?);
    try testing.expectEqualStrings(
        "git commit --no-verify (skips git hooks)",
        direct_nv.hard_lock.?,
    );

    // flags={"--no-verify"} on commit also triggers hard lock.
    const flag_nv = ops.classify_policy(.{
        .verb = .commit,
        .flags = &.{"--no-verify"},
    });
    try testing.expectEqualStrings("git commit --no-verify", flag_nv.exec_target);
    try testing.expectEqualStrings("commit.no_verify", flag_nv.git_target.?);
    try testing.expect(flag_nv.hard_lock != null);

    // flags={"--hard"} on reset triggers reset.hard lock.
    const flag_hard = ops.classify_policy(.{
        .verb = .reset,
        .flags = &.{"--hard"},
    });
    try testing.expectEqualStrings("reset.hard", flag_hard.git_target.?);
    try testing.expectEqualStrings("git reset --hard", flag_hard.hard_lock.?);

    // flags={"--force-with-lease"} on push triggers push.force lock.
    const flag_fwl = ops.classify_policy(.{
        .verb = .push,
        .flags = &.{"--force-with-lease"},
    });
    try testing.expectEqualStrings("push.force", flag_fwl.git_target.?);
    try testing.expect(flag_fwl.hard_lock != null);

    // flags={"--staged"} on restore "." avoids whole-worktree discard lock.
    const flag_staged_restore = ops.classify_policy(.{
        .verb = .restore,
        .paths = &.{"."},
        .flags = &.{"--staged"},
    });
    try testing.expectEqual(@as(?[]const u8, null), flag_staged_restore.hard_lock);

    // flags={"-D"} on branch classifies as branch.delete.
    const flag_br_del = ops.classify_policy(.{
        .verb = .branch,
        .name = "topic",
        .flags = &.{"-D"},
    });
    try testing.expectEqualStrings("branch.delete", flag_br_del.git_target.?);
    try testing.expect(flag_br_del.mutating);
}

test "git ops: CLI-flag-in-paths guard catches flags across verbs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct {
        in: ops.Input,
        expect_substr: []const u8,
    }{
        .{ .in = .{ .verb = .rm, .paths = &.{"--cached"} }, .expect_substr = "cached=true" },
        .{
            .in = .{ .verb = .restore, .paths = &.{"--staged"} },
            .expect_substr = "staged=true",
        },
        .{
            .in = .{ .verb = .reset, .paths = &.{"--hard"} },
            .expect_substr = "mode=\"hard\"",
        },
        .{ .in = .{ .verb = .diff, .paths = &.{"-w"} }, .expect_substr = "ignore_space=true" },
        .{
            .in = .{ .verb = .commit, .message = "x", .paths = &.{"--no-verify"} },
            .expect_substr = "no_verify=true",
        },
        .{
            .in = .{ .verb = .status, .paths = &.{"--ignored"} },
            .expect_substr = "ignored=true",
        },
        .{
            .in = .{ .verb = .log, .paths = &.{"--no-merges"} },
            .expect_substr = "no_merges=true",
        },
        .{
            .in = .{ .verb = .stash, .action = "push", .paths = &.{"--keep-index"} },
            .expect_substr = "keep_index=true",
        },
        .{
            .in = .{ .verb = .show, .rev = "HEAD", .path = "--stat" },
            .expect_substr = "stat=true",
        },
        .{
            .in = .{ .verb = .show, .rev = "HEAD", .paths = &.{"--name-only"} },
            .expect_substr = "names=true",
        },
        .{
            .in = .{ .verb = .blame, .path = "-w" },
            .expect_substr = "ignore_space=true",
        },
    };
    for (cases) |c| {
        const res = try ops.validate(arena, c.in);
        try testing.expect(res == .err);
        try testing.expect(std.mem.find(u8, res.err, "is a CLI flag, not a file path") != null);
        try testing.expect(std.mem.find(u8, res.err, c.expect_substr) != null);
    }
}

test "git ops: new typed fields emit expected git argv" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // status: untracked=no, ignored=true.
    const st = try expect_ok(arena, .{
        .verb = .status,
        .untracked = "no",
        .ignored = true,
    });
    try testing.expect(has(st.argv, "--untracked-files=no"));
    try testing.expect(has(st.argv, "--ignored"));

    // diff: ignore_space on working diff and on rev show.
    const df1 = try expect_ok(arena, .{ .verb = .diff, .ignore_space = true });
    try testing.expect(has(df1.argv, "-w"));
    const df2 = try expect_ok(arena, .{ .verb = .diff, .rev = "HEAD", .ignore_space = true });
    try testing.expect(has(df2.argv, "-w"));

    // log: no_merges, first_parent, all, pickaxe.
    const lg = try expect_ok(arena, .{
        .verb = .log,
        .no_merges = true,
        .first_parent = true,
        .all = true,
        .pickaxe = "apply_flags",
    });
    try testing.expect(has(lg.argv, "--no-merges"));
    try testing.expect(has(lg.argv, "--first-parent"));
    try testing.expect(has(lg.argv, "--all"));
    try testing.expect(has(lg.argv, "-Sapply_flags"));

    const bad_pickaxe = try ops.validate(arena, .{ .verb = .log, .pickaxe = "a\nb" });
    try testing.expect(bad_pickaxe == .err);

    // show: paths and names_only, plus rejecting spec+paths.
    const sh = try expect_ok(arena, .{
        .verb = .show,
        .rev = "HEAD",
        .names_only = true,
        .paths = &.{"server/src/git/ops.zig"},
    });
    try testing.expect(has(sh.argv, "--name-only"));
    try testing.expect(has(sh.argv, "server/src/git/ops.zig"));

    const bad_show = try ops.validate(arena, .{
        .verb = .show,
        .spec = "HEAD:a.zig",
        .paths = &.{"b.zig"},
    });
    try testing.expect(bad_show == .err);

    // blame: ignore_space.
    const bl = try expect_ok(arena, .{
        .verb = .blame,
        .path = "server/src/git/ops.zig",
        .ignore_space = true,
    });
    try testing.expect(has(bl.argv, "-w"));

    // stash: keep_index and staged on push.
    const sth = try expect_ok(arena, .{
        .verb = .stash,
        .action = "push",
        .keep_index = true,
        .staged = true,
    });
    try testing.expect(has(sth.argv, "--keep-index"));
    try testing.expect(has(sth.argv, "--staged"));

    // commit: no_verify emits --no-verify and sets hard_lock in plan.policy.
    const cm = try expect_ok(arena, .{
        .verb = .commit,
        .message = "Skip hook",
        .no_verify = true,
    });
    try testing.expect(has(cm.argv, "--no-verify"));
    try testing.expectEqualStrings("commit.no_verify", cm.policy.git_target.?);
    try testing.expect(cm.policy.hard_lock != null);
}

test "git ops: name-status, show -s, stash actions in flags, and inline value flags" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const df = try expect_ok(arena, .{ .verb = .diff, .flags = &.{"--name-status"} });
    try testing.expect(has(df.argv, "--name-status"));

    const lg = try expect_ok(arena, .{
        .verb = .log,
        .flags = &.{ "--name-status", "--grep=wip-security", "--max-count=5" },
    });
    try testing.expect(has(lg.argv, "--name-status"));
    try testing.expect(has(lg.argv, "--grep=wip-security"));
    try testing.expectEqual(@as(usize, 5), lg.limit);

    const sh = try expect_ok(arena, .{
        .verb = .show,
        .rev = "HEAD",
        .flags = &.{ "-s", "--name-status" },
    });
    try testing.expect(has(sh.argv, "-s"));
    try testing.expect(has(sh.argv, "--name-status"));

    const st_list = try expect_ok(arena, .{ .verb = .stash, .flags = &.{"list"} });
    try testing.expectEqualStrings("stash.list", st_list.action);
    try testing.expect(!st_list.mutating);

    const st_push = try expect_ok(arena, .{
        .verb = .stash,
        .flags = &.{ "push", "-u", "-m=wip" },
    });
    try testing.expectEqualStrings("stash.push", st_push.action);
    try testing.expect(has(st_push.argv, "--include-untracked"));
    try testing.expect(has(st_push.argv, "wip"));
}
