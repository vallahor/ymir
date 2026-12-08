//! Tests for native Zig durable workflows (`plain` and `solo`), journal crash recovery,
//! and custom Lua over native dispatch precedence.

const std = @import("std");
const testing = std.testing;
const workers_db = @import("../subagent/db.zig");
const run_module = @import("../subagent/run.zig");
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
    try testing.expectEqual(@as(?native.NativeWorkflow, null), native.NativeWorkflow.parse("lane"));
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
        .blocked => return error.TestUnexpectedResult,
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
            .passed => return error.TestUnexpectedResult,
        }
    }

    try testing.expectError(
        error.InvalidOutcome,
        native.Outcome.decode_json(gpa, "{\"status\":\"unknown\"}"),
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
    var tdb = try workers_db.TestDb.init();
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
        .name = "worker-a",
        .model = "fast-model",
        .worktree = true,
        .now_ms = 10_000,
        .callbacks = host.callbacks(),
    };

    var r1 = try native.step(gpa, opts);
    defer r1.deinit(gpa);
    const waited_id = switch (r1) {
        .wait => |w| blk: {
            try testing.expectEqual(run_module.WaitKind.worker, w.kind);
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
            .blocked => return error.TestUnexpectedResult,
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
        .blocked => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(lookups_before, host.lookup_calls);
}

test "native workflow: plain child failure, non-pass report, and start refusal" {
    var tdb = try workers_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // 1. Child failed -> blocked(worker_failed)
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
                    try testing.expectEqual(native.BlockCause.worker_failed, b.cause);
                    try testing.expectEqualStrings("process crashed", b.detail);
                },
                .passed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
    }

    // 2. Child done with status=issues -> blocked(worker_issues)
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
                    try testing.expectEqual(native.BlockCause.worker_issues, b.cause);
                    try testing.expectEqualStrings("missing test", b.detail);
                },
                .passed => return error.TestUnexpectedResult,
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
                .passed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);

        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(native.BlockCause.refused, b.cause),
                .passed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
    }
}

test "native workflow: solo happy path passes after worker pass, clean branch, and check ok" {
    var tdb = try workers_db.TestDb.init();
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
            .blocked => return error.TestUnexpectedResult,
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
    var tdb = try workers_db.TestDb.init();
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
            .passed => return error.TestUnexpectedResult,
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
            .passed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.inspect_calls);
    try testing.expectEqual(@as(u32, 1), host.check_calls);
}

test "native workflow: solo missing check config returns blocked no_checks" {
    var tdb = try workers_db.TestDb.init();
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
                .passed => return error.TestUnexpectedResult,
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
                .passed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.inspect_calls);
        try testing.expectEqual(@as(u32, 0), host.check_calls);
    }
}

test "native workflow: solo dirty tree returns blocked dirty_tree without running check" {
    var tdb = try workers_db.TestDb.init();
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
            .passed => return error.TestUnexpectedResult,
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u32, 1), host.start_calls);
    try testing.expectEqual(@as(u32, 1), host.inspect_calls);
    try testing.expectEqual(@as(u32, 0), host.check_calls);
}

test "native workflow: solo main branch returns blocked main_branch without running check" {
    var tdb = try workers_db.TestDb.init();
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
                .passed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 1), host.inspect_calls);
        try testing.expectEqual(@as(u32, 0), host.check_calls);
    }
}

test "native workflow: solo worker failed or non-pass skips inspect_tree and run_check" {
    var tdb = try workers_db.TestDb.init();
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
            .expected = .worker_failed,
        },
        .{
            .owner = "yw_0000000000002021",
            .state = .died,
            .report = .none,
            .expected = .worker_failed,
        },
        .{
            .owner = "yw_0000000000002022",
            .state = .done,
            .report = .issues,
            .expected = .worker_issues,
        },
        .{
            .owner = "yw_0000000000002023",
            .state = .done,
            .report = .blocked,
            .expected = .worker_issues,
        },
        .{
            .owner = "yw_0000000000002024",
            .state = .done,
            .report = .none,
            .expected = .worker_issues,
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
            .task = "worker negative path",
            .now_ms = 20_000,
            .callbacks = host.callbacks(),
        };

        var r1 = try native.step(gpa, opts);
        defer r1.deinit(gpa);
        try testing.expect(r1 == .wait);

        host.complete_child(c.state, c.report, "worker note", "worker err", "feat/skip", "");
        var r2 = try native.step(gpa, opts);
        defer r2.deinit(gpa);
        switch (r2) {
            .done => |o| switch (o) {
                .blocked => |b| try testing.expectEqual(c.expected, b.cause),
                .passed => return error.TestUnexpectedResult,
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(@as(u32, 1), host.start_calls);
        try testing.expectEqual(@as(u32, 0), host.inspect_calls);
        try testing.expectEqual(@as(u32, 0), host.check_calls);
    }
}

test "native workflow: solo crash recovery at every journal checkpoint converges identically" {
    var tdb = try workers_db.TestDb.init();
    defer tdb.deinit();
    const gpa = testing.allocator;

    // Helper: canonical solo work input JSON matching native.zig.
    const work_input_json =
        "{\"workflow\":\"solo\",\"kind\":\"code\",\"task\":\"ship s3\"," ++
        "\"name\":\"\",\"model\":\"\",\"worktree\":true,\"group\":\"\"}";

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
