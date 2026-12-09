//! Tests for native Zig durable workflows (`plain` and `solo`), journal crash recovery,
//! and custom Lua over native dispatch precedence.

const std = @import("std");
const testing = std.testing;
const subagents_db = @import("../subagent/db.zig");
const run_module = @import("../subagent/run.zig");
const strategy = @import("../subagent/strategy.zig");
const journal = @import("journal.zig");
const runtime = @import("runtime.zig");
const native = @import("native.zig");

const MockHost = struct {
    start_calls: u32 = 0,
    lookup_calls: u32 = 0,
    inspect_calls: u32 = 0,
    check_calls: u32 = 0,

    refuse_start: ?[]const u8 = null,
    last_kind: ?run_module.TaskKind = null,
    last_task: []const u8 = "",
    last_worktree: bool = false,
    last_model: []const u8 = "",
    last_check_target: ?native.CheckTarget = null,

    child_id: []const u8 = "",
    child_state: ?run_module.State = null,
    child_report: run_module.Report = .none,
    child_result: []const u8 = "",
    child_error: []const u8 = "",
    child_branch: []const u8 = "",
    child_head: []const u8 = "",

    tree_state: native.TreeState = .{ .branch = "feat/s3", .dirty = false },
    check_result: native.CheckResult = .passed,
    provide_check_callback: bool = true,

    fn callbacks(self: *MockHost) native.NativeCallbacks {
        return .{
            .ctx = self,
            .start_child = on_start_child,
            .lookup_child = on_lookup_child,
            .inspect_tree = on_inspect_tree,
            .run_check = if (self.provide_check_callback) on_run_check else null,
        };
    }

    fn complete_child(
        self: *MockHost,
        state: run_module.State,
        report: run_module.Report,
        result: []const u8,
        err_text: []const u8,
        branch: []const u8,
        head: []const u8,
    ) void {
        self.child_state = state;
        self.child_report = report;
        self.child_result = result;
        self.child_error = err_text;
        self.child_branch = branch;
        self.child_head = head;
    }

    fn on_start_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        spec: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.start_calls += 1;
        self.last_kind = spec.kind;
        self.last_task = spec.task;
        self.last_worktree = spec.worktree;
        self.last_model = spec.model;
        if (self.refuse_start) |why| {
            return .{ .refused = why };
        }
        const id_copy = try arena.dupe(u8, spec.id);
        self.child_id = spec.id;
        if (self.child_state == null) {
            self.child_state = .running;
        }
        return .{ .ok = id_copy };
    }

    fn on_lookup_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        id: []const u8,
    ) runtime.CallbackError!?runtime.ChildStatus {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.lookup_calls += 1;
        const st = self.child_state orelse return null;
        if (self.child_id.len > 0 and !std.mem.eql(u8, self.child_id, id)) return null;
        return .{
            .id = try arena.dupe(u8, id),
            .state = st,
            .result = self.child_result,
            .@"error" = self.child_error,
            .status = self.child_report,
            .branch = self.child_branch,
            .head = self.child_head,
        };
    }

    fn on_inspect_tree(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        target: native.CheckTarget,
    ) runtime.CallbackError!native.TreeState {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.inspect_calls += 1;
        self.last_check_target = target;
        return self.tree_state;
    }

    fn on_run_check(
        ctx: *anyopaque,
        _: std.mem.Allocator,
        target: native.CheckTarget,
    ) runtime.CallbackError!native.CheckResult {
        const self: *MockHost = @ptrCast(@alignCast(ctx));
        self.check_calls += 1;
        self.last_check_target = target;
        return self.check_result;
    }
};

test "native workflow: parse, main branch check, and Outcome JSON round-trip" {
    const gpa = testing.allocator;

    try testing.expectEqual(
        @as(?native.NativeWorkflow, .plain),
        native.NativeWorkflow.parse("plain"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .solo),
        native.NativeWorkflow.parse("solo"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .lane),
        native.NativeWorkflow.parse("lane"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .review),
        native.NativeWorkflow.parse("review"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .review_panel),
        native.NativeWorkflow.parse("review_panel"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .finding),
        native.NativeWorkflow.parse("finding"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .finding_fan),
        native.NativeWorkflow.parse("finding_fan"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .design),
        native.NativeWorkflow.parse("design"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, .docs),
        native.NativeWorkflow.parse("docs"),
    );
    try testing.expectEqual(
        @as(?native.NativeWorkflow, null),
        native.NativeWorkflow.parse("unknown"),
    );
    try testing.expectEqual(
        native.GroupPolicy.one_for_all,
        native.NativeWorkflow.review_panel.group_policy(),
    );
    try testing.expectEqual(
        native.GroupPolicy.rest_for_one,
        native.NativeWorkflow.finding_fan.group_policy(),
    );
    try testing.expectEqual(
        native.GroupPolicy.none,
        native.NativeWorkflow.review.group_policy(),
    );
    try testing.expectEqual(
        @as(?native.ReviewScope, .policy),
        native.ReviewScope.parse("policy"),
    );
    try testing.expectEqual(
        @as(?native.ReviewScope, .tests),
        native.ReviewScope.parse("tests"),
    );
    try testing.expectEqual(
        @as(?native.ReviewScope, .behavior),
        native.ReviewScope.parse("behavior"),
    );
    try testing.expectEqual(
        @as(?native.ReviewScope, null),
        native.ReviewScope.parse("other"),
    );
    try testing.expectEqual(@as(?native.NativeWorkflow, null), native.NativeWorkflow.parse("SOLO"));
    try testing.expectEqual(@as(?native.NativeWorkflow, null), native.NativeWorkflow.parse(""));

    try testing.expect(native.is_main_branch("main"));
    try testing.expect(native.is_main_branch("master"));
    try testing.expect(!native.is_main_branch("feat/s3"));
    try testing.expect(!native.is_main_branch("main-branch"));
    try testing.expect(!native.is_main_branch(""));

    const passed_json = try (native.Outcome{ .passed = "all checks passed" }).encode_json(gpa);
    defer gpa.free(passed_json);
    var passed_back = try native.Outcome.decode_json(gpa, passed_json);
    defer passed_back.deinit(gpa);
    switch (passed_back) {
        .passed => |summary| try testing.expectEqualStrings("all checks passed", summary),
        .blocked, .reviewed => return error.TestUnexpectedResult,
    }

    for (std.enums.values(native.BlockCause)) |cause| {
        const encoded = try (native.Outcome{
            .blocked = .{ .cause = cause, .detail = "typed detail" },
        }).encode_json(gpa);
        defer gpa.free(encoded);
        var decoded = try native.Outcome.decode_json(gpa, encoded);
        defer decoded.deinit(gpa);
        switch (decoded) {
            .blocked => |b| {
                try testing.expectEqual(cause, b.cause);
                try testing.expectEqualStrings("typed detail", b.detail);
            },
            .passed, .reviewed => return error.TestUnexpectedResult,
        }
    }

    try testing.expectError(
        error.InvalidOutcome,
        native.Outcome.decode_json(gpa, "{\"status\":\"unknown\"}"),
    );
    const reviewed_blockers = [_][]const u8{ "missing test", "leaked fd" };
    const reviewed_json = try (native.Outcome{ .reviewed = .{
        .verdict = .changes,
        .blockers = &reviewed_blockers,
        .summary = "2 blockers found",
    } }).encode_json(gpa);
    defer gpa.free(reviewed_json);
    var reviewed_back = try native.Outcome.decode_json(gpa, reviewed_json);
    defer reviewed_back.deinit(gpa);
    switch (reviewed_back) {
        .reviewed => |rev| {
            try testing.expectEqual(.changes, rev.verdict);
            try testing.expectEqual(@as(usize, 2), rev.blockers.len);
            try testing.expectEqualStrings("missing test", rev.blockers[0]);
            try testing.expectEqualStrings("leaked fd", rev.blockers[1]);
            try testing.expectEqualStrings("2 blockers found", rev.summary);
        },
        .passed, .blocked => return error.TestUnexpectedResult,
    }

    try testing.expectError(
        error.InvalidOutcome,
        native.Outcome.decode_json(gpa, "{\"status\":\"reviewed\",\"verdict\":\"maybe\"}"),
    );
    try testing.expectError(
        error.InvalidOutcome,
        native.Outcome.decode_json(gpa, "{\"status\":\"blocked\",\"cause\":\"bogus\"}"),
    );
    try testing.expectError(
        error.InvalidOutcome,
        native.Outcome.decode_json(gpa, "not-json"),
    );
}

test "native workflow: plain happy path suspends while running and passes on done" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000001001";

    var host: MockHost = .{};
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .plain,
        .task = "implement native plain",
        .kind = .code,
        .name = "subagent-a",
        .model = "fast-model",
        .worktree = true,
        .now_ms = 10_000,
        .callbacks = host.callbacks(),
    };

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const waited_id = switch (r1) {
        .wait => |w| blk: {
            try testing.expectEqual(run_module.WaitKind.subagent, w.kind);
            try testing.expect(w.arg.len > 0);
            break :blk w.arg;
        },
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(@as(?run_module.TaskKind, .code), host.last_kind);
    try testing.expectEqualStrings("implement native plain", host.last_task);
    try testing.expect(host.last_worktree);
    try testing.expectEqualStrings("fast-model", host.last_model);

    // Replaying while still running suspends without re-invoking start_child.
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    switch (r2) {
        .wait => |w| try testing.expectEqualStrings(waited_id, w.arg),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);

    // Child finishes with pass -> workflow completes passed.
    host.complete_child(.done, .pass, "plain work done", "", "feat/plain", "abc123");
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    switch (r3) {
        .done => |o| switch (o) {
            .passed => |summary| try testing.expectEqualStrings("plain work done", summary),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(@as(u32, 0), host.inspect_calls);
    try testing.expectEqual(@as(u32, 0), host.check_calls);

    // Replaying via runtime-compatible replay() uses journal only and produces canonical JSON.
    const lookups_before = host.lookup_calls;
    var r4 = try native.replay(gpa, opts);
    defer r4.deinit(gpa);
    const json_text = switch (r4) {
        .done => |s| s,
        else => return error.TestUnexpectedResult,
    };
    var decoded = try native.Outcome.decode_json(gpa, json_text);
    defer decoded.deinit(gpa);
    switch (decoded) {
        .passed => |summary| try testing.expectEqualStrings("plain work done", summary),
        .blocked, .reviewed => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(lookups_before, host.lookup_calls);
}

test "native workflow: plain child failure, non-pass report, and start refusal" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // 1. Child failed -> blocked(subagent_failed)
    {
        var host: MockHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000001011",
            .workflow = .plain,
            .task = "fail task",
            .now_ms = 10_000,
            .callbacks = host.callbacks(),
        };
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);

        host.complete_child(.failed, .none, "", "process crashed", "feat/fail", "");
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.subagent_failed, b.cause);
                    try testing.expectEqualStrings("process crashed", b.detail);
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
    }

    // 2. Child done with status=issues -> blocked(subagent_issues)
    {
        var host: MockHost = .{};
        host.complete_child(.done, .issues, "missing test", "", "feat/issues", "");
        var res = try native.step(gpa, .{
            .db = tdb.db,
            .owner = "yw_0000000000001012",
            .workflow = .plain,
            .task = "issues task",
            .now_ms = 10_000,
            .callbacks = host.callbacks(),
        });
        defer res.deinit(gpa);
        switch (res) {
            .done => |o| switch (o) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.subagent_issues, b.cause);
                    try testing.expectEqualStrings("missing test", b.detail);
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // 3. start_child refused -> blocked(refused), no re-invocation on replay
    {
        var host: MockHost = .{ .refuse_start = "slot limit reached" };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000001013",
            .workflow = .plain,
            .task = "refused task",
            .now_ms = 10_000,
            .callbacks = host.callbacks(),
        };
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        switch (r1) {
            .done => |o| switch (o) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.refused, b.cause);
                    try testing.expectEqualStrings("slot limit reached", b.detail);
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.refused, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
    }
}

test "native workflow: solo happy path passes after subagent pass, clean branch, and check ok" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000002001";

    var host: MockHost = .{
        .tree_state = .{ .branch = "feat/fix-race", .dirty = false },
        .check_result = .passed,
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .solo,
        .task = "fix race condition",
        .kind = .fix,
        .worktree = true,
        .now_ms = 20_000,
        .callbacks = host.callbacks(),
    };

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(@as(u32, 0), host.inspect_calls);
    try testing.expectEqual(@as(u32, 0), host.check_calls);

    host.complete_child(.done, .pass, "race fixed", "", "feat/fix-race", "deadbeef");
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    switch (r2) {
        .done => |o| switch (o) {
            .passed => |summary| try testing.expectEqualStrings("race fixed", summary),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.inspect_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);

    const target = host.last_check_target orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("feat/fix-race", target.branch);
    try testing.expectEqualStrings("deadbeef", target.head);

    // Verify journal schema rows: step 1 (.fix) done, step 2 (.check) done.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const steps = try journal.journal_load(tdb.db, arena_state.allocator(), owner);
    try testing.expectEqual(@as(usize, 2), steps.len);
    try testing.expectEqual(journal.Verb.fix, steps[0].verb);
    try testing.expectEqual(journal.State.done, steps[0].state);
    try testing.expectEqual(journal.Verb.check, steps[1].verb);
    try testing.expectEqual(journal.State.done, steps[1].state);
}

test "native workflow: solo check fail returns blocked check_failed" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000002002";

    var host: MockHost = .{
        .tree_state = .{ .branch = "feat/broken-test", .dirty = false },
        .check_result = .{ .failed = .{ .exit_code = 1, .output = "unit test failed" } },
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = owner,
        .workflow = .solo,
        .task = "refactor parser",
        .now_ms = 20_000,
        .callbacks = host.callbacks(),
    };

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);

    host.complete_child(.done, .pass, "refactored", "", "feat/broken-test", "111111");
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    switch (r2) {
        .done => |o| switch (o) {
            .blocked => |b| {
                try testing.expectEqual(native.BlockCause.check_failed, b.cause);
                try testing.expectEqualStrings("unit test failed", b.detail);
            },
            .passed, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.inspect_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);

    // Replaying does not re-run inspect_tree or run_check.
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    switch (r3) {
        .done => |o| switch (o) {
            .blocked => |b| try testing.expectEqual(native.BlockCause.check_failed, b.cause),
            .passed, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.inspect_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);
}

test "native workflow: solo missing check config returns blocked no_checks" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // 1. Callback returns CheckResult.missing_config
    {
        var host: MockHost = .{
            .tree_state = .{ .branch = "feat/no-cfg", .dirty = false },
            .check_result = .missing_config,
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000002003",
            .workflow = .solo,
            .task = "change without checks",
            .now_ms = 20_000,
            .callbacks = host.callbacks(),
        };
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);

        host.complete_child(.done, .pass, "done", "", "feat/no-cfg", "222222");
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.no_checks, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.inspect_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);
    }

    // 2. Null run_check callback also resolves to blocked(no_checks), never silent pass
    {
        var host: MockHost = .{
            .tree_state = .{ .branch = "feat/no-cb", .dirty = false },
            .provide_check_callback = false,
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000002004",
            .workflow = .solo,
            .task = "null check callback",
            .now_ms = 20_000,
            .callbacks = host.callbacks(),
        };
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);

        host.complete_child(.done, .pass, "done", "", "feat/no-cb", "333333");
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.no_checks, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.inspect_calls);
        try testing.expectEqual(@as(u32, 0), host.check_calls);
    }
}

test "native workflow: solo dirty tree returns blocked dirty_tree without running check" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    var host: MockHost = .{
        .tree_state = .{ .branch = "feat/dirty", .dirty = true },
        .check_result = .passed,
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = "yw_0000000000002005",
        .workflow = .solo,
        .task = "leave dirty file",
        .now_ms = 20_000,
        .callbacks = host.callbacks(),
    };

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    try testing.expect(r1 == .wait);

    host.complete_child(.done, .pass, "done", "", "feat/dirty", "444444");
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    switch (r2) {
        .done => |o| switch (o) {
            .blocked => |b| try testing.expectEqual(native.BlockCause.dirty_tree, b.cause),
            .passed, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.inspect_calls);
    try testing.expectEqual(@as(u32, 0), host.check_calls);
}

test "native workflow: solo main branch returns blocked main_branch without running check" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    for ([_][]const u8{ "main", "master" }, 0..) |branch, i| {
        var owner_buf: [20]u8 = undefined;
        const owner = std.fmt.bufPrint(&owner_buf, "yw_000000000000201{d}", .{i}) catch
            return error.TestUnexpectedResult;

        var host: MockHost = .{
            .tree_state = .{ .branch = branch, .dirty = false },
            .check_result = .passed,
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .solo,
            .task = "work on protected branch",
            .now_ms = 20_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);

        host.complete_child(.done, .pass, "done", "", branch, "555555");
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.main_branch, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.inspect_calls);
        try testing.expectEqual(@as(u32, 0), host.check_calls);
    }
}

test "native workflow: solo subagent failed or non-pass skips inspect_tree and run_check" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    const Case = struct {
        owner: []const u8,
        state: run_module.State,
        report: run_module.Report,
        expected: native.BlockCause,
    };
    const cases = [_]Case{
        .{
            .owner = "yw_0000000000002020",
            .state = .failed,
            .report = .none,
            .expected = .subagent_failed,
        },
        .{
            .owner = "yw_0000000000002021",
            .state = .died,
            .report = .none,
            .expected = .subagent_failed,
        },
        .{
            .owner = "yw_0000000000002022",
            .state = .done,
            .report = .issues,
            .expected = .subagent_issues,
        },
        .{
            .owner = "yw_0000000000002023",
            .state = .done,
            .report = .blocked,
            .expected = .subagent_issues,
        },
        .{
            .owner = "yw_0000000000002024",
            .state = .done,
            .report = .none,
            .expected = .subagent_issues,
        },
    };

    for (cases) |c| {
        var host: MockHost = .{
            .tree_state = .{ .branch = "feat/skip", .dirty = false },
            .check_result = .passed,
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = c.owner,
            .workflow = .solo,
            .task = "subagent negative path",
            .now_ms = 20_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);

        host.complete_child(c.state, c.report, "subagent note", "subagent err", "feat/skip", "");
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(c.expected, b.cause),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 0), host.inspect_calls);
        try testing.expectEqual(@as(u32, 0), host.check_calls);
    }
}

test "native workflow: solo crash recovery at every journal checkpoint converges identically" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // Helper: canonical solo work input JSON matching native.zig.
    const work_input_json =
        "{\"workflow\":\"solo\",\"kind\":\"code\",\"task\":\"ship s3\"," ++
        "\"name\":\"\",\"model\":\"\",\"effort\":\"\",\"base_branch\":\"\"," ++
        "\"handoff\":\"\",\"worktree\":true,\"group\":\"\"," ++
        "\"route_index\":0,\"quota_wait\":0}";

    // Baseline clean run -> capture expected canonical JSON outcome.
    const baseline_json = blk: {
        const owner = "yw_0000000000003000";
        var host: MockHost = .{
            .tree_state = .{ .branch = "feat/s3", .dirty = false },
            .check_result = .passed,
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .solo,
            .task = "ship s3",
            .kind = .code,
            .worktree = true,
            .now_ms = 30_000,
            .callbacks = host.callbacks(),
        };
        var w = try native.replay(gpa, opts);
        defer w.deinit(gpa);
        try testing.expect(w == .wait);
        host.complete_child(.done, .pass, "shipped s3", "", "feat/s3", "cafe001");
        var done = try native.replay(gpa, opts);
        errdefer done.deinit(gpa);
        const text = switch (done) {
            .done => |s| s,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);
        break :blk text;
    };
    defer gpa.free(baseline_json);

    // Checkpoint 1: crash right after work journal_begin (before start_child ran).
    {
        const owner = "yw_0000000000003001";
        _ = try journal.journal_begin(tdb.db, owner, .code, work_input_json, 30_000);
        var host: MockHost = .{
            .tree_state = .{ .branch = "feat/s3", .dirty = false },
            .check_result = .passed,
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .solo,
            .task = "ship s3",
            .kind = .code,
            .worktree = true,
            .now_ms = 30_010,
            .callbacks = host.callbacks(),
        };
        var r1 = try native.replay(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);
        try testing.expectEqual(@as(u32, 1), host.start_calls);

        host.complete_child(.done, .pass, "shipped s3", "", "feat/s3", "cafe001");
        var r2 = try native.replay(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |s| try testing.expectEqualStrings(baseline_json, s),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);
    }

    // Checkpoint 1b: crash right after start_child succeeded and before journal_child committed.
    {
        const owner = "yw_0000000000003002";
        _ = try journal.journal_begin(tdb.db, owner, .code, work_input_json, 30_000);
        var id_buf: [19]u8 = undefined;
        const derived_id = run_module.request_run_id(&id_buf, owner, "wf.1.1");

        var host: MockHost = .{
            .start_calls = 1,
            .child_id = derived_id,
            .tree_state = .{ .branch = "feat/s3", .dirty = false },
            .check_result = .passed,
        };
        host.complete_child(.done, .pass, "shipped s3", "", "feat/s3", "cafe001");
        var res = try native.replay(gpa, .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .solo,
            .task = "ship s3",
            .kind = .code,
            .worktree = true,
            .now_ms = 30_010,
            .callbacks = host.callbacks(),
        });
        defer res.deinit(gpa);
        switch (res) {
            .done => |s| try testing.expectEqualStrings(baseline_json, s),
            else => return error.TestUnexpectedResult,
        }
        // Must NOT call start_child a second time.
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);
    }

    // Checkpoint 2: crash right after work completes (step 1 done, step 2 not started).
    {
        const owner = "yw_0000000000003003";
        var id_buf: [19]u8 = undefined;
        const child_id = run_module.request_run_id(&id_buf, owner, "wf.1.1");
        const s1 = try journal.journal_begin(tdb.db, owner, .code, work_input_json, 30_000);
        try journal.journal_child(tdb.db, s1, child_id);
        const s1_res = try std.fmt.allocPrint(
            gpa,
            "{{\"child_id\":\"{s}\",\"state\":\"done\",\"report\":\"pass\"," ++
                "\"result\":\"shipped s3\",\"error\":\"\",\"branch\":\"feat/s3\"," ++
                "\"head\":\"cafe001\",\"refused\":\"\"}}",
            .{child_id},
        );
        defer gpa.free(s1_res);
        try journal.journal_end(tdb.db, s1, .{ .done = s1_res }, 30_005);

        var host: MockHost = .{
            .start_calls = 1,
            .tree_state = .{ .branch = "feat/s3", .dirty = false },
            .check_result = .passed,
        };
        var res = try native.replay(gpa, .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .solo,
            .task = "ship s3",
            .kind = .code,
            .worktree = true,
            .now_ms = 30_010,
            .callbacks = host.callbacks(),
        });
        defer res.deinit(gpa);
        switch (res) {
            .done => |s| try testing.expectEqualStrings(baseline_json, s),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 0), host.lookup_calls);
        try testing.expectEqual(@as(u32, 1), host.inspect_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);
    }

    // Checkpoint 3: crash right after check begins (step 1 done, step 2 running before run_check).
    {
        const owner = "yw_0000000000003004";
        var id_buf: [19]u8 = undefined;
        const child_id = run_module.request_run_id(&id_buf, owner, "wf.1.1");
        const s1 = try journal.journal_begin(tdb.db, owner, .code, work_input_json, 30_000);
        try journal.journal_child(tdb.db, s1, child_id);
        const s1_res = try std.fmt.allocPrint(
            gpa,
            "{{\"child_id\":\"{s}\",\"state\":\"done\",\"report\":\"pass\"," ++
                "\"result\":\"shipped s3\",\"error\":\"\",\"branch\":\"feat/s3\"," ++
                "\"head\":\"cafe001\",\"refused\":\"\"}}",
            .{child_id},
        );
        defer gpa.free(s1_res);
        try journal.journal_end(tdb.db, s1, .{ .done = s1_res }, 30_005);

        const check_input_json = try std.fmt.allocPrint(
            gpa,
            "{{\"workflow\":\"solo\",\"child_id\":\"{s}\"," ++
                "\"branch\":\"feat/s3\",\"head\":\"cafe001\"}}",
            .{child_id},
        );
        defer gpa.free(check_input_json);
        _ = try journal.journal_begin(tdb.db, owner, .check, check_input_json, 30_006);

        var host: MockHost = .{
            .start_calls = 1,
            .tree_state = .{ .branch = "feat/s3", .dirty = false },
            .check_result = .passed,
        };
        var res = try native.replay(gpa, .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .solo,
            .task = "ship s3",
            .kind = .code,
            .worktree = true,
            .now_ms = 30_020,
            .callbacks = host.callbacks(),
        });
        defer res.deinit(gpa);
        switch (res) {
            .done => |s| try testing.expectEqualStrings(baseline_json, s),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 0), host.lookup_calls);
        try testing.expectEqual(@as(u32, 1), host.inspect_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);

        // Verify step 2 recorded attempt == 2 after host-restart retry.
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const steps = try journal.journal_load(tdb.db, arena_state.allocator(), owner);
        try testing.expectEqual(@as(usize, 2), steps.len);
        try testing.expectEqual(@as(u32, 2), steps[1].attempt);
        try testing.expectEqual(journal.State.done, steps[1].state);
    }

    // Checkpoint 4: crash right after check completes (both steps done -> zero callback calls).
    {
        const owner = "yw_0000000000003000";
        var host: MockHost = .{
            .start_calls = 1,
            .check_calls = 1,
            .tree_state = .{ .branch = "main", .dirty = true },
            .check_result = .missing_config,
        };
        var res = try native.replay(gpa, .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .solo,
            .task = "ship s3",
            .kind = .code,
            .worktree = true,
            .now_ms = 30_050,
            .callbacks = host.callbacks(),
        });
        defer res.deinit(gpa);
        switch (res) {
            .done => |s| try testing.expectEqualStrings(baseline_json, s),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 0), host.lookup_calls);
        try testing.expectEqual(@as(u32, 0), host.inspect_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);
    }
}

test "native workflow: select_workflow gives custom Lua precedence over native built-ins" {
    const Registry = struct {
        solo_code: ?[]const u8 = null,
        custom_code: ?[]const u8 = null,

        fn lookup(self: *@This()) native.CustomLookup {
            return .{ .ctx = self, .find = find };
        }

        fn find(ctx: *anyopaque, name: []const u8) ?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, name, "solo")) return self.solo_code;
            if (std.mem.eql(u8, name, "deploy")) return self.custom_code;
            return null;
        }
    };

    var reg: Registry = .{
        .solo_code = "return 'custom solo'",
        .custom_code = "return 'deploy'",
    };

    // Custom Lua named "solo" overrides native .solo.
    const solo_override = native.select_workflow("solo", reg.lookup()) orelse
        return error.TestUnexpectedResult;
    switch (solo_override) {
        .custom_lua => |code| try testing.expectEqualStrings("return 'custom solo'", code),
        .native => return error.TestUnexpectedResult,
    }

    // Absent custom "plain" falls back to native .plain.
    const plain_fallback = native.select_workflow("plain", reg.lookup()) orelse
        return error.TestUnexpectedResult;
    switch (plain_fallback) {
        .native => |wf| try testing.expectEqual(native.NativeWorkflow.plain, wf),
        .custom_lua => return error.TestUnexpectedResult,
    }

    // Custom Lua without a native counterpart resolves to custom_lua.
    const custom_only = native.select_workflow("deploy", reg.lookup()) orelse
        return error.TestUnexpectedResult;
    switch (custom_only) {
        .custom_lua => |code| try testing.expectEqualStrings("return 'deploy'", code),
        .native => return error.TestUnexpectedResult,
    }

    // Removing custom "solo" restores native .solo.
    reg.solo_code = null;
    const solo_native = native.select_workflow("solo", reg.lookup()) orelse
        return error.TestUnexpectedResult;
    switch (solo_native) {
        .native => |wf| try testing.expectEqual(native.NativeWorkflow.solo, wf),
        .custom_lua => return error.TestUnexpectedResult,
    }

    // Unknown name returns null.
    try testing.expectEqual(
        @as(?native.WorkflowDef, null),
        native.select_workflow("missing", reg.lookup()),
    );

    // Null lookup falls back cleanly to native built-ins and null for unknown.
    const no_lookup_solo = native.select_workflow("solo", null) orelse
        return error.TestUnexpectedResult;
    switch (no_lookup_solo) {
        .native => |wf| try testing.expectEqual(native.NativeWorkflow.solo, wf),
        .custom_lua => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(
        @as(?native.WorkflowDef, null),
        native.select_workflow("missing", null),
    );
}

const RecordedStart = struct {
    id_buf: [32]u8 = undefined,
    id_len: usize = 0,
    req_buf: [64]u8 = undefined,
    req_len: usize = 0,
    model_buf: [128]u8 = undefined,
    model_len: usize = 0,
    effort: ?strategy.Effort = null,
    branch_buf: [128]u8 = undefined,
    branch_len: usize = 0,
    handoff_buf: [256]u8 = undefined,
    handoff_len: usize = 0,

    fn id(self: *const RecordedStart) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    fn req_id(self: *const RecordedStart) []const u8 {
        return self.req_buf[0..self.req_len];
    }

    fn model(self: *const RecordedStart) []const u8 {
        return self.model_buf[0..self.model_len];
    }

    fn base_branch(self: *const RecordedStart) []const u8 {
        return self.branch_buf[0..self.branch_len];
    }

    fn handoff(self: *const RecordedStart) []const u8 {
        return self.handoff_buf[0..self.handoff_len];
    }
};

fn copy_trunc(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

const FallbackHost = struct {
    const MAX_CHILDREN = 32;

    start_calls: u32 = 0,
    lookup_calls: u32 = 0,
    commit_wip_calls: u32 = 0,
    inspect_calls: u32 = 0,
    check_calls: u32 = 0,

    starts: [MAX_CHILDREN]RecordedStart = undefined,
    start_count: usize = 0,

    child_ids: [MAX_CHILDREN][32]u8 = undefined,
    child_id_lens: [MAX_CHILDREN]usize = @splat(0),
    child_statuses: [MAX_CHILDREN]runtime.ChildStatus = undefined,
    child_count: usize = 0,

    wip_result: native.WipCommitResult = .{ .committed = .{
        .branch = "feat/wip-branch",
        .head = "wip0001",
    } },
    provide_wip_callback: bool = true,
    last_wip_child_buf: [32]u8 = undefined,
    last_wip_child_len: usize = 0,

    tree_state: native.TreeState = .{ .branch = "feat/wip-branch", .dirty = false },
    check_result: native.CheckResult = .passed,
    last_check_child_buf: [32]u8 = undefined,
    last_check_child_len: usize = 0,

    fn callbacks(self: *FallbackHost) native.NativeCallbacks {
        return .{
            .ctx = self,
            .start_child = on_start_child,
            .lookup_child = on_lookup_child,
            .inspect_tree = on_inspect_tree,
            .run_check = on_run_check,
            .commit_wip = if (self.provide_wip_callback) on_commit_wip else null,
        };
    }

    fn latest_child_id(self: *const FallbackHost) []const u8 {
        return self.starts[self.start_count - 1].id();
    }

    fn set_child_status(
        self: *FallbackHost,
        child_id: []const u8,
        status: runtime.ChildStatus,
    ) void {
        for (0..self.child_count) |idx| {
            const existing_id = self.child_ids[idx][0..self.child_id_lens[idx]];
            if (std.mem.eql(u8, existing_id, child_id)) {
                self.child_statuses[idx] = status;
                self.child_statuses[idx].id = existing_id;
                return;
            }
        }
        const idx = self.child_count;
        self.child_id_lens[idx] = copy_trunc(&self.child_ids[idx], child_id);
        self.child_statuses[idx] = status;
        self.child_statuses[idx].id = self.child_ids[idx][0..self.child_id_lens[idx]];
        self.child_count += 1;
    }

    fn on_start_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        spec: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult {
        const self: *FallbackHost = @ptrCast(@alignCast(ctx));
        self.start_calls += 1;

        var rec: RecordedStart = .{};
        rec.id_len = copy_trunc(&rec.id_buf, spec.id);
        rec.req_len = copy_trunc(&rec.req_buf, spec.request_id);
        rec.model_len = copy_trunc(&rec.model_buf, spec.model);
        rec.effort = spec.effort;
        rec.branch_len = copy_trunc(&rec.branch_buf, spec.base_branch);
        rec.handoff_len = copy_trunc(&rec.handoff_buf, spec.handoff);
        self.starts[self.start_count] = rec;
        self.start_count += 1;

        self.set_child_status(spec.id, .{
            .id = spec.id,
            .state = .running,
        });
        return .{ .ok = try arena.dupe(u8, spec.id) };
    }

    fn on_lookup_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        id: []const u8,
    ) runtime.CallbackError!?runtime.ChildStatus {
        const self: *FallbackHost = @ptrCast(@alignCast(ctx));
        self.lookup_calls += 1;
        for (0..self.child_count) |idx| {
            const existing_id = self.child_ids[idx][0..self.child_id_lens[idx]];
            if (std.mem.eql(u8, existing_id, id)) {
                const st = self.child_statuses[idx];
                return .{
                    .id = try arena.dupe(u8, existing_id),
                    .state = st.state,
                    .result = try arena.dupe(u8, st.result),
                    .@"error" = try arena.dupe(u8, st.@"error"),
                    .status = st.status,
                    .branch = try arena.dupe(u8, st.branch),
                    .head = try arena.dupe(u8, st.head),
                    .verdict = st.verdict,
                    .end_cause = st.end_cause,
                    .content_flagged = st.content_flagged,
                    .reset_at_ms = st.reset_at_ms,
                    .answer = try arena.dupe(u8, st.answer),
                };
            }
        }
        return null;
    }

    fn on_commit_wip(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        target: native.CheckTarget,
    ) runtime.CallbackError!native.WipCommitResult {
        const self: *FallbackHost = @ptrCast(@alignCast(ctx));
        self.commit_wip_calls += 1;
        self.last_wip_child_len = copy_trunc(&self.last_wip_child_buf, target.child_id);
        return switch (self.wip_result) {
            .committed => |c| .{ .committed = .{
                .branch = try arena.dupe(u8, c.branch),
                .head = try arena.dupe(u8, c.head),
            } },
            .clean => |c| .{ .clean = .{
                .branch = try arena.dupe(u8, c.branch),
                .head = try arena.dupe(u8, c.head),
            } },
            .failed => |why| .{ .failed = try arena.dupe(u8, why) },
        };
    }

    fn on_inspect_tree(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        target: native.CheckTarget,
    ) runtime.CallbackError!native.TreeState {
        const self: *FallbackHost = @ptrCast(@alignCast(ctx));
        self.inspect_calls += 1;
        self.last_check_child_len = copy_trunc(&self.last_check_child_buf, target.child_id);
        return .{
            .branch = try arena.dupe(u8, self.tree_state.branch),
            .dirty = self.tree_state.dirty,
        };
    }

    fn on_run_check(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        target: native.CheckTarget,
    ) runtime.CallbackError!native.CheckResult {
        const self: *FallbackHost = @ptrCast(@alignCast(ctx));
        self.check_calls += 1;
        self.last_check_child_len = copy_trunc(&self.last_check_child_buf, target.child_id);
        return switch (self.check_result) {
            .passed => .passed,
            .missing_config => .missing_config,
            .failed => |f| .{ .failed = .{
                .exit_code = f.exit_code,
                .output = try arena.dupe(u8, f.output),
            } },
        };
    }
};

test "native workflow: triggers_route_fallback enforces closed EndCause rules" {
    try testing.expect(native.triggers_route_fallback(.{
        .id = "c1",
        .state = .failed,
        .end_cause = .quota,
    }));
    try testing.expect(native.triggers_route_fallback(.{
        .id = "c1",
        .state = .failed,
        .end_cause = .login,
    }));
    try testing.expect(native.triggers_route_fallback(.{
        .id = "c1",
        .state = .failed,
        .end_cause = .provider,
        .content_flagged = true,
    }));

    try testing.expect(!native.triggers_route_fallback(.{
        .id = "c1",
        .state = .failed,
        .end_cause = .provider,
        .content_flagged = false,
    }));

    for ([_]run_module.EndCause{
        .none,
        .done,
        .connection,
        .overload,
        .context_limit,
        .start,
        .tool,
        .crash,
        .cancelled,
        .host_restart,
        .other,
        .limit,
        .step_limit,
        .no_report,
    }) |cause| {
        try testing.expect(!native.triggers_route_fallback(.{
            .id = "c1",
            .state = .failed,
            .end_cause = cause,
            .content_flagged = true,
        }));
    }
}

test "native workflow: quota commits WIP once and starts new run on route 2" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    const routes = [_]strategy.RouteEntry{
        .{ .model = "provider-a/model-1", .effort = .medium },
        .{ .model = "provider-b/model-2", .effort = .high },
    };

    var host: FallbackHost = .{
        .wip_result = .{ .committed = .{ .branch = "feat/s4-lane", .head = "wip111" } },
        .tree_state = .{ .branch = "feat/s4-lane", .dirty = false },
        .check_result = .passed,
    };
    const opts: native.Options = .{
        .db = tdb.db,
        .owner = "yw_0000000000004001",
        .workflow = .solo,
        .task = "implement fallback",
        .kind = .code,
        .subagent_routes = &routes,
        .worktree = true,
        .now_ms = 40_000,
        .callbacks = host.callbacks(),
    };

    // Pass 1: starts route 1.
    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const child1_id = switch (r1) {
        .wait => |w| blk: {
            try testing.expectEqual(run_module.WaitKind.subagent, w.kind);
            break :blk try gpa.dupe(u8, w.arg);
        },
        else => return error.TestUnexpectedResult,
    };
    defer gpa.free(child1_id);
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqualStrings("provider-a/model-1", host.starts[0].model());
    try testing.expectEqual(@as(?strategy.Effort, .medium), host.starts[0].effort);
    try testing.expectEqualStrings("", host.starts[0].base_branch());
    try testing.expectEqualStrings("", host.starts[0].handoff());

    // Route 1 hits quota with partial answer.
    host.set_child_status(child1_id, .{
        .id = child1_id,
        .state = .failed,
        .@"error" = "quota exceeded",
        .branch = "feat/s4-lane",
        .head = "old000",
        .end_cause = .quota,
        .answer = "parsed config, tests remaining",
    });

    // Pass 2: commits WIP once, starts a NEW run on route 2 with base_branch and handoff.
    var r2 = try native.step(gpa, opts);
    defer r2.deinit(gpa);
    const child2_id = switch (r2) {
        .wait => |w| blk: {
            try testing.expectEqual(run_module.WaitKind.subagent, w.kind);
            break :blk try gpa.dupe(u8, w.arg);
        },
        else => return error.TestUnexpectedResult,
    };
    defer gpa.free(child2_id);

    try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expect(!std.mem.eql(u8, child1_id, child2_id));
    try testing.expect(!std.mem.eql(u8, host.starts[0].req_id(), host.starts[1].req_id()));
    try testing.expectEqualStrings("provider-b/model-2", host.starts[1].model());
    try testing.expectEqual(@as(?strategy.Effort, .high), host.starts[1].effort);
    try testing.expectEqualStrings("feat/s4-lane", host.starts[1].base_branch());
    try testing.expectEqualStrings("parsed config, tests remaining", host.starts[1].handoff());

    // Route 2 completes cleanly -> solo runs check on route 2's child and passes.
    host.set_child_status(child2_id, .{
        .id = child2_id,
        .state = .done,
        .status = .pass,
        .result = "finished on route 2",
        .branch = "feat/s4-lane",
        .head = "done222",
        .end_cause = .done,
    });
    var r3 = try native.step(gpa, opts);
    defer r3.deinit(gpa);
    switch (r3) {
        .done => |o| switch (o) {
            .passed => |summary| try testing.expectEqualStrings("finished on route 2", summary),
            .blocked, .reviewed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.inspect_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);
    try testing.expectEqualStrings(
        child2_id,
        host.last_check_child_buf[0..host.last_check_child_len],
    );

    // Replaying after completion performs zero additional callbacks.
    var r4 = try native.step(gpa, opts);
    defer r4.deinit(gpa);
    try testing.expect(r4 == .done and r4.done == .passed);
    try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
    try testing.expectEqual(@as(u32, 2), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);
}

test "native workflow: login and content_flagged provider trigger WIP commit and route 2 fallback" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    const routes = [_]strategy.RouteEntry{
        .{ .model = "provider-a/model-1", .effort = .high },
        .{ .model = "provider-b/model-2", .effort = .high },
    };

    const Case = struct {
        owner: []const u8,
        cause: run_module.EndCause,
        content_flagged: bool,
        wip: native.WipCommitResult,
    };
    const cases = [_]Case{
        .{
            .owner = "yw_0000000000004010",
            .cause = .login,
            .content_flagged = false,
            .wip = .{ .committed = .{ .branch = "feat/login-wip", .head = "aaa1" } },
        },
        .{
            .owner = "yw_0000000000004011",
            .cause = .provider,
            .content_flagged = true,
            .wip = .{ .clean = .{ .branch = "feat/flag-clean", .head = "bbb2" } },
        },
    };

    for (cases) |c| {
        var host: FallbackHost = .{ .wip_result = c.wip };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = c.owner,
            .workflow = .plain,
            .task = "review patch",
            .kind = .review,
            .subagent_routes = &routes,
            .worktree = true,
            .now_ms = 41_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);
        const child1 = try gpa.dupe(u8, host.latest_child_id());
        defer gpa.free(child1);

        host.set_child_status(child1, .{
            .id = child1,
            .state = .failed,
            .@"error" = "provider stop",
            .end_cause = c.cause,
            .content_flagged = c.content_flagged,
            .answer = "handoff notes",
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        try testing.expect(r2 == .wait);
        const child2 = try gpa.dupe(u8, host.latest_child_id());
        defer gpa.free(child2);

        try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
        try testing.expectEqual(@as(u32, 2), host.start_calls);
        try testing.expect(!std.mem.eql(u8, child1, child2));
        try testing.expectEqualStrings("provider-b/model-2", host.starts[1].model());
        try testing.expectEqualStrings("handoff notes", host.starts[1].handoff());

        host.set_child_status(child2, .{
            .id = child2,
            .state = .done,
            .status = .pass,
            .result = "recovered on route 2",
            .end_cause = .done,
        });
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        switch (r3) {
            .done => |o| switch (o) {
                .passed => |s| try testing.expectEqualStrings("recovered on route 2", s),
                .blocked, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
    }
}

test "native workflow: connection and non-flagged provider do not commit WIP or change routes" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    const routes = [_]strategy.RouteEntry{
        .{ .model = "provider-a/model-1", .effort = .medium },
        .{ .model = "provider-b/model-2", .effort = .medium },
    };

    const Case = struct {
        owner: []const u8,
        cause: run_module.EndCause,
        err_text: []const u8,
    };
    const cases = [_]Case{
        .{ .owner = "yw_0000000000004020", .cause = .connection, .err_text = "socket reset" },
        .{ .owner = "yw_0000000000004021", .cause = .provider, .err_text = "500 internal" },
    };

    for (cases) |c| {
        var host: FallbackHost = .{};
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = c.owner,
            .workflow = .solo,
            .task = "stay on route",
            .kind = .code,
            .subagent_routes = &routes,
            .worktree = true,
            .now_ms = 42_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);
        const child1 = try gpa.dupe(u8, host.latest_child_id());
        defer gpa.free(child1);

        host.set_child_status(child1, .{
            .id = child1,
            .state = .failed,
            .@"error" = c.err_text,
            .end_cause = c.cause,
            .content_flagged = false,
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.subagent_failed, b.cause);
                    try testing.expectEqualStrings(c.err_text, b.detail);
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 0), host.commit_wip_calls);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 0), host.check_calls);
    }
}

test "native workflow: wip commit failure blocks with wip_commit_failed without starting route 2" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    const routes = [_]strategy.RouteEntry{
        .{ .model = "provider-a/model-1", .effort = .medium },
        .{ .model = "provider-b/model-2", .effort = .medium },
    };

    // 1. commit_wip returns .failed
    {
        var host: FallbackHost = .{
            .wip_result = .{ .failed = "merge conflict in worktree" },
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000004030",
            .workflow = .plain,
            .task = "wip fail",
            .subagent_routes = &routes,
            .now_ms = 43_000,
            .callbacks = host.callbacks(),
        };
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        const child1 = try gpa.dupe(u8, host.latest_child_id());
        defer gpa.free(child1);

        host.set_child_status(child1, .{
            .id = child1,
            .state = .failed,
            .end_cause = .quota,
        });

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| {
                    try testing.expectEqual(native.BlockCause.wip_commit_failed, b.cause);
                    try testing.expectEqualStrings("merge conflict in worktree", b.detail);
                },
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
        try testing.expectEqual(@as(u32, 1), host.start_calls);

        // Replay returns the journaled wip_commit_failed without re-invoking commit_wip.
        var r3 = try native.step(gpa, opts);
        defer r3.deinit(gpa);
        try testing.expect(r3 == .done and r3.done == .blocked and
            r3.done.blocked.cause == .wip_commit_failed);
        try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
    }

    // 2. Missing commit_wip callback blocks with wip_commit_failed.
    {
        var host: FallbackHost = .{ .provide_wip_callback = false };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = "yw_0000000000004031",
            .workflow = .plain,
            .task = "missing wip cb",
            .subagent_routes = &routes,
            .now_ms = 43_500,
            .callbacks = host.callbacks(),
        };
        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        const child1 = try gpa.dupe(u8, host.latest_child_id());
        defer gpa.free(child1);
        host.set_child_status(child1, .{
            .id = child1,
            .state = .failed,
            .end_cause = .quota,
        });
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(
                    native.BlockCause.wip_commit_failed,
                    b.cause,
                ),
                .passed, .reviewed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
    }
}

test "native workflow: spent routes wait on reset timer up to 3 waits then block quota_exhausted" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // 1. Multi-route list with explicit reset_at_ms: 3 timer waits, then quota_exhausted.
    {
        const routes = [_]strategy.RouteEntry{
            .{ .model = "provider-a/model-1", .effort = .medium },
            .{ .model = "provider-b/model-2", .effort = .high },
        };
        var host: FallbackHost = .{
            .wip_result = .{ .committed = .{ .branch = "feat/quota-loop", .head = "h0" } },
        };
        var now_ms: i64 = 50_000;
        const owner = "yw_0000000000004040";

        // 4 full cycles across the 2 routes (3 timer waits between cycles 0->1, 1->2, 2->3).
        var cycle: u32 = 0;
        while (cycle <= native.MAX_QUOTA_WAITS) : (cycle += 1) {
            // Route 0 starts via step() on cycle 0; later cycles start after timer wake.
            if (cycle == 0) {
                var s0 = try native.step(gpa, .{
                    .db = tdb.db,
                    .owner = owner,
                    .workflow = .plain,
                    .task = "exhaust routes",
                    .subagent_routes = &routes,
                    .now_ms = now_ms,
                    .callbacks = host.callbacks(),
                });
                defer s0.deinit(gpa);
                try testing.expect(s0 == .wait and s0.wait.kind == .subagent);
            }
            const c0 = try gpa.dupe(u8, host.latest_child_id());
            defer gpa.free(c0);
            try testing.expectEqualStrings(
                "provider-a/model-1",
                host.starts[host.start_count - 1].model(),
            );
            host.set_child_status(c0, .{
                .id = c0,
                .state = .failed,
                .@"error" = "quota r0",
                .end_cause = .quota,
            });

            // Advances to Route 1.
            var s1 = try native.step(gpa, .{
                .db = tdb.db,
                .owner = owner,
                .workflow = .plain,
                .task = "exhaust routes",
                .subagent_routes = &routes,
                .now_ms = now_ms,
                .callbacks = host.callbacks(),
            });
            defer s1.deinit(gpa);
            try testing.expect(s1 == .wait and s1.wait.kind == .subagent);
            const c1 = try gpa.dupe(u8, host.latest_child_id());
            defer gpa.free(c1);
            try testing.expectEqualStrings(
                "provider-b/model-2",
                host.starts[host.start_count - 1].model(),
            );

            const reset_at = now_ms + 30_000;
            host.set_child_status(c1, .{
                .id = c1,
                .state = .failed,
                .@"error" = "quota r1",
                .end_cause = .quota,
                .reset_at_ms = reset_at,
            });

            var after_r1 = try native.step(gpa, .{
                .db = tdb.db,
                .owner = owner,
                .workflow = .plain,
                .task = "exhaust routes",
                .subagent_routes = &routes,
                .now_ms = now_ms,
                .callbacks = host.callbacks(),
            });
            defer after_r1.deinit(gpa);

            if (cycle < native.MAX_QUOTA_WAITS) {
                switch (after_r1) {
                    .wait => |w| {
                        try testing.expectEqual(run_module.WaitKind.timer, w.kind);
                        try testing.expectEqual(reset_at, w.until_ms);
                    },
                    else => return error.TestUnexpectedResult,
                }
                // Replaying before reset_at stays suspended on the same timer without extra starts.
                const starts_before = host.start_calls;
                const wips_before = host.commit_wip_calls;
                var still_waiting = try native.step(gpa, .{
                    .db = tdb.db,
                    .owner = owner,
                    .workflow = .plain,
                    .task = "exhaust routes",
                    .subagent_routes = &routes,
                    .now_ms = reset_at - 1,
                    .callbacks = host.callbacks(),
                });
                defer still_waiting.deinit(gpa);
                try testing.expect(still_waiting == .wait and
                    still_waiting.wait.kind == .timer and
                    still_waiting.wait.until_ms == reset_at);
                try testing.expectEqual(starts_before, host.start_calls);
                try testing.expectEqual(wips_before, host.commit_wip_calls);

                // Advance clock to reset_at -> wakes timer, resets to route 0 on committed branch.
                now_ms = reset_at;
                var woke = try native.step(gpa, .{
                    .db = tdb.db,
                    .owner = owner,
                    .workflow = .plain,
                    .task = "exhaust routes",
                    .subagent_routes = &routes,
                    .now_ms = now_ms,
                    .callbacks = host.callbacks(),
                });
                defer woke.deinit(gpa);
                try testing.expect(woke == .wait and woke.wait.kind == .subagent);
                try testing.expectEqualStrings(
                    "feat/quota-loop",
                    host.starts[host.start_count - 1].base_branch(),
                );
            } else {
                // After 3 waits, cycle 3 exhaustion blocks immediately with quota_exhausted.
                switch (after_r1) {
                    .done => |o| switch (o) {
                        .blocked => |b| {
                            try testing.expectEqual(native.BlockCause.quota_exhausted, b.cause);
                            try testing.expectEqualStrings("quota r1", b.detail);
                        },
                        .passed, .reviewed => return error.TestUnexpectedResult,
                    },
                    else => return error.TestUnexpectedResult,
                }
            }
        }

        // Every started run across all 4 cycles x 2 routes = 8 runs has a unique child_id.
        try testing.expectEqual(@as(usize, 8), host.start_count);
        for (0..host.start_count) |i| {
            for (i + 1..host.start_count) |j| {
                try testing.expect(!std.mem.eql(u8, host.starts[i].id(), host.starts[j].id()));
            }
        }
    }

    // 2. Empty subagent_routes (single route using caller model/effort) with null reset_at_ms
    //    uses DEFAULT_QUOTA_BACKOFF_MS and blocks quota_exhausted after 3 waits.
    {
        var host: FallbackHost = .{
            .wip_result = .{ .clean = .{ .branch = "feat/single", .head = "s1" } },
        };
        var now_ms: i64 = 100_000;
        const owner = "yw_0000000000004041";

        var step0 = try native.step(gpa, .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .plain,
            .task = "single route",
            .model = "custom/model-only",
            .effort = .medium,
            .now_ms = now_ms,
            .callbacks = host.callbacks(),
        });
        defer step0.deinit(gpa);
        try testing.expect(step0 == .wait and step0.wait.kind == .subagent);
        try testing.expectEqualStrings("custom/model-only", host.starts[0].model());
        try testing.expectEqual(@as(?strategy.Effort, .medium), host.starts[0].effort);

        var w: u32 = 0;
        while (w <= native.MAX_QUOTA_WAITS) : (w += 1) {
            const cid = try gpa.dupe(u8, host.latest_child_id());
            defer gpa.free(cid);
            host.set_child_status(cid, .{
                .id = cid,
                .state = .failed,
                .@"error" = "single route quota",
                .end_cause = .quota,
                .reset_at_ms = null,
            });
            var res = try native.step(gpa, .{
                .db = tdb.db,
                .owner = owner,
                .workflow = .plain,
                .task = "single route",
                .model = "custom/model-only",
                .effort = .medium,
                .now_ms = now_ms,
                .callbacks = host.callbacks(),
            });
            defer res.deinit(gpa);

            if (w < native.MAX_QUOTA_WAITS) {
                try testing.expect(res == .wait and res.wait.kind == .timer);
                try testing.expectEqual(
                    now_ms + native.DEFAULT_QUOTA_BACKOFF_MS,
                    res.wait.until_ms,
                );
                now_ms = res.wait.until_ms;
                var wake = try native.step(gpa, .{
                    .db = tdb.db,
                    .owner = owner,
                    .workflow = .plain,
                    .task = "single route",
                    .model = "custom/model-only",
                    .effort = .medium,
                    .now_ms = now_ms,
                    .callbacks = host.callbacks(),
                });
                defer wake.deinit(gpa);
                try testing.expect(wake == .wait and wake.wait.kind == .subagent);
            } else {
                switch (res) {
                    .done => |o| switch (o) {
                        .blocked => |b| try testing.expectEqual(
                            native.BlockCause.quota_exhausted,
                            b.cause,
                        ),
                        .passed, .reviewed => return error.TestUnexpectedResult,
                    },
                    else => return error.TestUnexpectedResult,
                }
            }
        }
        try testing.expectEqual(@as(usize, 4), host.start_count);
    }
}

test "native workflow: fallback crash recovery never double-commits or resumes" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    const routes = [_]strategy.RouteEntry{
        .{ .model = "provider-a/model-1", .effort = .medium },
        .{ .model = "provider-b/model-2", .effort = .high },
    };

    // Baseline clean fallback run: route 1 quota -> WIP commit -> route 2 pass -> check pass.
    const owner_base = "yw_0000000000004050";
    const baseline_json = blk: {
        var host: FallbackHost = .{
            .wip_result = .{ .committed = .{ .branch = "feat/recover", .head = "wip9" } },
            .tree_state = .{ .branch = "feat/recover", .dirty = false },
            .check_result = .passed,
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner_base,
            .workflow = .solo,
            .task = "crash safe fallback",
            .kind = .code,
            .subagent_routes = &routes,
            .worktree = true,
            .now_ms = 60_000,
            .callbacks = host.callbacks(),
        };
        var p1 = try native.replay(gpa, opts);
        defer p1.deinit(gpa);
        try testing.expect(p1 == .wait);
        const c1 = try gpa.dupe(u8, host.latest_child_id());
        defer gpa.free(c1);

        host.set_child_status(c1, .{
            .id = c1,
            .state = .failed,
            .@"error" = "quota hit",
            .branch = "feat/recover",
            .head = "old1",
            .end_cause = .quota,
            .answer = "checkpoint handoff",
        });
        var p2 = try native.replay(gpa, opts);
        defer p2.deinit(gpa);
        try testing.expect(p2 == .wait);
        const c2 = try gpa.dupe(u8, host.latest_child_id());
        defer gpa.free(c2);
        try testing.expect(!std.mem.eql(u8, c1, c2));

        host.set_child_status(c2, .{
            .id = c2,
            .state = .done,
            .status = .pass,
            .result = "recovered cleanly",
            .branch = "feat/recover",
            .head = "final2",
            .end_cause = .done,
        });
        var p3 = try native.replay(gpa, opts);
        errdefer p3.deinit(gpa);
        const out = switch (p3) {
            .done => |s| s,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
        try testing.expectEqual(@as(u32, 2), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);
        break :blk out;
    };
    defer gpa.free(baseline_json);

    // Load baseline journal steps so we can seed exact partial crash checkpoints on fresh owners.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base_steps = try journal.journal_load(tdb.db, arena, owner_base);
    // Expected 4 steps: 1=work(route 0), 2=handoff(WIP commit), 3=work(route 1), 4=check.
    try testing.expectEqual(@as(usize, 4), base_steps.len);
    try testing.expectEqual(journal.Verb.code, base_steps[0].verb);
    try testing.expectEqual(journal.Verb.handoff, base_steps[1].verb);
    try testing.expectEqual(journal.Verb.code, base_steps[2].verb);
    try testing.expectEqual(journal.Verb.check, base_steps[3].verb);

    // Checkpoint A: crash right after step 2 (.handoff WIP commit) finished, before step 3 starts.
    {
        const owner = "yw_0000000000004051";
        var id1_buf: [19]u8 = undefined;
        const c1 = run_module.request_run_id(&id1_buf, owner, "wf.1.1");
        const s1 = try journal.journal_begin(tdb.db, owner, .code, base_steps[0].input, 60_000);
        try journal.journal_child(tdb.db, s1, c1);
        const rec1 = try std.fmt.allocPrint(
            arena,
            "{{\"child_id\":\"{s}\",\"state\":\"failed\",\"report\":\"none\"," ++
                "\"result\":\"\",\"error\":\"quota hit\",\"branch\":\"feat/recover\"," ++
                "\"head\":\"old1\",\"refused\":\"\",\"end_cause\":\"quota\"," ++
                "\"content_flagged\":false,\"reset_at_ms\":null," ++
                "\"answer\":\"checkpoint handoff\"}}",
            .{c1},
        );
        try journal.journal_end(tdb.db, s1, .{
            .failed = .{ .cause = .child_failed, .result = rec1 },
        }, 60_005);

        const wip_input = try std.fmt.allocPrint(
            arena,
            "{{\"workflow\":\"solo\",\"child_id\":\"{s}\",\"branch\":\"feat/recover\"," ++
                "\"head\":\"old1\",\"route_index\":0,\"quota_wait\":0}}",
            .{c1},
        );
        const s2 = try journal.journal_begin(tdb.db, owner, .handoff, wip_input, 60_006);
        try journal.journal_end(tdb.db, s2, .{
            .done = "{\"status\":\"committed\",\"branch\":\"feat/recover\"," ++
                "\"head\":\"wip9\",\"detail\":\"\"}",
        }, 60_007);

        var host: FallbackHost = .{
            .commit_wip_calls = 1, // simulates the pre-crash commit
            .tree_state = .{ .branch = "feat/recover", .dirty = false },
            .check_result = .passed,
        };
        const opts: native.Options = .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .solo,
            .task = "crash safe fallback",
            .kind = .code,
            .subagent_routes = &routes,
            .worktree = true,
            .now_ms = 60_010,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.replay(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);
        const c2 = try gpa.dupe(u8, host.latest_child_id());
        defer gpa.free(c2);

        // Must NOT re-invoke commit_wip; must start a NEW distinct child on route 2.
        try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expect(!std.mem.eql(u8, c1, c2));
        try testing.expectEqualStrings("provider-b/model-2", host.starts[0].model());
        try testing.expectEqualStrings("feat/recover", host.starts[0].base_branch());
        try testing.expectEqualStrings("checkpoint handoff", host.starts[0].handoff());

        host.set_child_status(c2, .{
            .id = c2,
            .state = .done,
            .status = .pass,
            .result = "recovered cleanly",
            .branch = "feat/recover",
            .head = "final2",
            .end_cause = .done,
        });
        var r2 = try native.replay(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |s| try testing.expectEqualStrings(baseline_json, s),
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);
    }

    // Checkpoint B: crash right after Route 2 start_child returned, before journal_child committed.
    {
        const owner = "yw_0000000000004052";
        var id1_buf: [19]u8 = undefined;
        const c1 = run_module.request_run_id(&id1_buf, owner, "wf.1.1");
        var id3_buf: [19]u8 = undefined;
        const c2 = run_module.request_run_id(&id3_buf, owner, "wf.3.1");
        try testing.expect(!std.mem.eql(u8, c1, c2));

        const s1 = try journal.journal_begin(tdb.db, owner, .code, base_steps[0].input, 60_000);
        try journal.journal_child(tdb.db, s1, c1);
        const rec1 = try std.fmt.allocPrint(
            arena,
            "{{\"child_id\":\"{s}\",\"state\":\"failed\",\"report\":\"none\"," ++
                "\"result\":\"\",\"error\":\"quota hit\",\"branch\":\"feat/recover\"," ++
                "\"head\":\"old1\",\"refused\":\"\",\"end_cause\":\"quota\"," ++
                "\"content_flagged\":false,\"reset_at_ms\":null," ++
                "\"answer\":\"checkpoint handoff\"}}",
            .{c1},
        );
        try journal.journal_end(tdb.db, s1, .{
            .failed = .{ .cause = .child_failed, .result = rec1 },
        }, 60_005);

        const wip_input = try std.fmt.allocPrint(
            arena,
            "{{\"workflow\":\"solo\",\"child_id\":\"{s}\",\"branch\":\"feat/recover\"," ++
                "\"head\":\"old1\",\"route_index\":0,\"quota_wait\":0}}",
            .{c1},
        );
        const s2 = try journal.journal_begin(tdb.db, owner, .handoff, wip_input, 60_006);
        try journal.journal_end(tdb.db, s2, .{
            .done = "{\"status\":\"committed\",\"branch\":\"feat/recover\"," ++
                "\"head\":\"wip9\",\"detail\":\"\"}",
        }, 60_007);

        // Step 3 began and child started on host as c2, then crashed before journal_child.
        _ = try journal.journal_begin(tdb.db, owner, .code, base_steps[2].input, 60_008);

        var host: FallbackHost = .{
            .commit_wip_calls = 1,
            .tree_state = .{ .branch = "feat/recover", .dirty = false },
            .check_result = .passed,
        };
        host.set_child_status(c2, .{
            .id = c2,
            .state = .done,
            .status = .pass,
            .result = "recovered cleanly",
            .branch = "feat/recover",
            .head = "final2",
            .end_cause = .done,
        });

        var res = try native.replay(gpa, .{
            .db = tdb.db,
            .owner = owner,
            .workflow = .solo,
            .task = "crash safe fallback",
            .kind = .code,
            .subagent_routes = &routes,
            .worktree = true,
            .now_ms = 60_020,
            .callbacks = host.callbacks(),
        });
        defer res.deinit(gpa);
        switch (res) {
            .done => |s| try testing.expectEqualStrings(baseline_json, s),
            else => return error.TestUnexpectedResult,
        }
        // Zero duplicate start_child and zero duplicate commit_wip!
        try testing.expectEqual(@as(u32, 0), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.commit_wip_calls);
        try testing.expectEqual(@as(u32, 1), host.check_calls);
    }
}

test "native workflow guard: recorded side effect fails once unless safe_to_repeat" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // First run a clean solo pass to capture the exact canonical step inputs.
    const seed_owner = "yw_natguard0000000";
    var seed_host: MockHost = .{};
    var seed_wait = try native.step(gpa, .{
        .db = tdb.db,
        .owner = seed_owner,
        .workflow = .solo,
        .task = "implement guard",
        .kind = .code,
        .worktree = true,
        .now_ms = 91_000,
        .callbacks = seed_host.callbacks(),
    });
    defer seed_wait.deinit(gpa);
    seed_host.complete_child(.done, .pass, "done", "", "feat/guard", "head1");
    var seed_done = try native.step(gpa, .{
        .db = tdb.db,
        .owner = seed_owner,
        .workflow = .solo,
        .task = "implement guard",
        .kind = .code,
        .worktree = true,
        .now_ms = 91_010,
        .callbacks = seed_host.callbacks(),
    });
    defer seed_done.deinit(gpa);
    const seed_steps = try journal.journal_load(tdb.db, arena, seed_owner);
    try testing.expectEqual(@as(usize, 2), seed_steps.len);

    // Case 1: step 2 has a recorded side effect with safe_to_repeat = false -> fails once.
    const blocked_owner = "yw_natguard0000001";
    const b1 = try journal.journal_begin(
        tdb.db,
        blocked_owner,
        seed_steps[0].verb,
        seed_steps[0].input,
        91_100,
    );
    try journal.journal_child(tdb.db, b1, seed_steps[0].child);
    try journal.journal_end(tdb.db, b1, .{ .done = seed_steps[0].result.? }, 91_101);

    const b2 = try journal.journal_begin(
        tdb.db,
        blocked_owner,
        seed_steps[1].verb,
        seed_steps[1].input,
        91_102,
    );
    try journal.journal_record_side_effect(tdb.db, b2, .git_mutation, "check_mutation", 91_103);

    var host1: MockHost = .{};
    var res1 = try native.step(gpa, .{
        .db = tdb.db,
        .owner = blocked_owner,
        .workflow = .solo,
        .task = "implement guard",
        .kind = .code,
        .worktree = true,
        .now_ms = 91_110,
        .callbacks = host1.callbacks(),
    });
    defer res1.deinit(gpa);
    switch (res1) {
        .failed => |msg| try testing.expect(
            std.mem.indexOf(u8, msg, "safe_to_repeat=true") != null,
        ),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 0), host1.inspect_calls);
    try testing.expectEqual(@as(u32, 0), host1.check_calls);

    const steps1 = try journal.journal_load(tdb.db, arena, blocked_owner);
    try testing.expectEqual(journal.State.failed, steps1[1].state);
    try testing.expectEqual(journal.Cause.failed_after_side_effect, steps1[1].cause);
    try testing.expectEqual(@as(u32, 1), steps1[1].attempt);

    // Case 2: step 2 created with safe_to_repeat = true retries and succeeds.
    const repeat_owner = "yw_natguard0000002";
    const r1 = try journal.journal_begin(
        tdb.db,
        repeat_owner,
        seed_steps[0].verb,
        seed_steps[0].input,
        91_200,
    );
    try journal.journal_child(tdb.db, r1, seed_steps[0].child);
    try journal.journal_end(tdb.db, r1, .{ .done = seed_steps[0].result.? }, 91_201);

    const r2 = try journal.journal_begin_with_policy(
        tdb.db,
        repeat_owner,
        seed_steps[1].verb,
        seed_steps[1].input,
        true,
        91_202,
    );
    try journal.journal_record_side_effect(tdb.db, r2, .git_mutation, "repeatable_check", 91_203);

    var host2: MockHost = .{};
    var res2 = try native.step(gpa, .{
        .db = tdb.db,
        .owner = repeat_owner,
        .workflow = .solo,
        .task = "implement guard",
        .kind = .code,
        .worktree = true,
        .now_ms = 91_210,
        .callbacks = host2.callbacks(),
    });
    defer res2.deinit(gpa);
    switch (res2) {
        .done => |o| switch (o) {
            .passed => {},
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host2.inspect_calls);
    try testing.expectEqual(@as(u32, 1), host2.check_calls);
    const steps2 = try journal.journal_load(tdb.db, arena, repeat_owner);
    try testing.expectEqual(journal.State.done, steps2[1].state);
    try testing.expectEqual(@as(u32, 2), steps2[1].attempt);
}

test "native workflow revision: pinned blocks with source_revision_changed before steps" {
    var tdb = try subagents_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Case 1: initial attempt with pinned revision mismatch blocks before any step runs.
    var host1: MockHost = .{};
    var res1 = try native.step(gpa, .{
        .db = tdb.db,
        .owner = "yw_natrev000000001",
        .workflow = .plain,
        .task = "should not start",
        .source_revision = .pinned,
        .enqueued_commit = "sha_111",
        .current_commit = "sha_222",
        .now_ms = 92_000,
        .callbacks = host1.callbacks(),
    });
    defer res1.deinit(gpa);
    switch (res1) {
        .done => |o| switch (o) {
            .blocked => |b| {
                try testing.expectEqual(native.BlockCause.source_revision_changed, b.cause);
                try testing.expect(
                    std.mem.indexOf(u8, b.detail, "source_revision_changed") != null,
                );
            },
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 0), host1.start_calls);
    const steps1 = try journal.journal_load(tdb.db, arena, "yw_natrev000000001");
    try testing.expectEqual(@as(usize, 0), steps1.len);

    // Case 2: resume with open running step and pinned meta mismatch marks step failed.
    const owner2 = "yw_natrev000000002";
    _ = try journal.register_run(tdb.db, arena, .{
        .run = owner2,
        .owner_session = "session:native",
        .enqueued_commit = "sha_111",
        .source_revision = .pinned,
        .created = 92_010,
    });
    _ = try journal.journal_begin(tdb.db, owner2, .code, "{}", 92_011);

    const RevHelper = struct {
        fn current_rev(_: *anyopaque, _: std.mem.Allocator) runtime.CallbackError![]const u8 {
            return "sha_333";
        }
    };
    var host2: MockHost = .{};
    var cb2 = host2.callbacks();
    cb2.current_revision = RevHelper.current_rev;

    var res2 = try native.step(gpa, .{
        .db = tdb.db,
        .owner = owner2,
        .workflow = .plain,
        .task = "should not resume",
        .now_ms = 92_020,
        .callbacks = cb2,
    });
    defer res2.deinit(gpa);
    switch (res2) {
        .done => |o| switch (o) {
            .blocked => |b| try testing.expectEqual(
                native.BlockCause.source_revision_changed,
                b.cause,
            ),
            else => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 0), host2.start_calls);
    try testing.expectEqual(@as(u32, 0), host2.lookup_calls);
    const steps2 = try journal.journal_load(tdb.db, arena, owner2);
    try testing.expectEqual(@as(usize, 1), steps2.len);
    try testing.expectEqual(journal.State.failed, steps2[0].state);
    try testing.expectEqual(journal.Cause.source_revision_changed, steps2[0].cause);
    try testing.expectEqual(@as(u32, 1), steps2[0].attempt);

    // Case 3: pinned matching commit runs normally.
    var host3: MockHost = .{};
    var res3 = try native.step(gpa, .{
        .db = tdb.db,
        .owner = "yw_natrev000000003",
        .workflow = .plain,
        .task = "pinned match",
        .source_revision = .pinned,
        .enqueued_commit = "sha_111",
        .current_commit = "sha_111",
        .now_ms = 92_030,
        .callbacks = host3.callbacks(),
    });
    defer res3.deinit(gpa);
    switch (res3) {
        .wait => {},
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host3.start_calls);
}
