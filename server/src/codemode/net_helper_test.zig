//! Tests for the `net{}` codemode helper (server/src/codemode/net_helper.zig): validation,
//! canonical round-trip, durable start/status/list, pause/step/resume/stop, digest-fenced edit,
//! argument refusal, and effect-bearing net execution + recovery across DB reopen.
const std = @import("std");
const testing = std.testing;
const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");
const net_helper = @import("net_helper.zig");
const clock_module = @import("../clock.zig");
const store = @import("../store/store.zig");
const nets = @import("../nets/root.zig");
const engine = nets.engine;

const FakeCatalog = struct {
    bash_exit: i64 = 0,
    bash_output: []const u8 = "ok\n",
    bash_calls: u32 = 0,
    last_args: []const u8 = "",
    gpa: std.mem.Allocator,

    const TOOLS = [_]catalog_module.Tool{.{
        .name = "bash",
        .description = "fake bash",
        .schema_json = "{}",
        .effect = .process,
    }};

    const VTABLE: catalog_module.Catalog.VTable = .{
        .list = list,
        .start = start,
        .wait = wait,
    };

    fn deinit(self: *FakeCatalog) void {
        if (self.last_args.len > 0) self.gpa.free(self.last_args);
    }

    fn catalog(self: *FakeCatalog) catalog_module.Catalog {
        return .{ .context = self, .vtable = &VTABLE };
    }

    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &TOOLS;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        const self: *FakeCatalog = @ptrCast(@alignCast(context));
        const KnownTool = enum { bash };
        if (std.meta.stringToEnum(KnownTool, name) == null) return error.UnknownTool;
        if (self.last_args.len > 0) self.gpa.free(self.last_args);
        self.last_args = try self.gpa.dupe(u8, args_json);
        self.bash_calls += 1;
        return @fromBackingInt(self.bash_calls);
    }

    fn wait(
        context: *anyopaque,
        _: catalog_module.CallId,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        const self: *FakeCatalog = @ptrCast(@alignCast(context));
        const details = try std.json.Stringify.valueAlloc(arena, .{
            .exit = self.bash_exit,
            .ms = @as(u64, 7),
            .output = self.bash_output,
        }, .{});
        return .{
            .text = self.bash_output,
            .details_json = details,
            .failed = self.bash_exit != 0,
        };
    }
};

const TestDb = struct {
    tmp: testing.TmpDir,
    db: store.Db,
    path_buf: [256]u8 = undefined,
    path_len: usize = 0,

    fn init() !TestDb {
        var t: TestDb = .{ .tmp = testing.tmpDir(.{}), .db = undefined };
        errdefer t.tmp.cleanup();
        const path = try std.mem.printSentinel(
            &t.path_buf,
            ".zig-cache/tmp/{s}/project.db",
            .{&t.tmp.sub_path},
            0,
        );
        t.path_len = path.len;
        var refusal: store.Refusal = .{};
        t.db = try store.open(.project, path, .read_write, &refusal);
        return t;
    }

    fn reopen(t: *TestDb) !void {
        t.db.close();
        var refusal: store.Refusal = .{};
        const path: [:0]const u8 = t.path_buf[0..t.path_len :0];
        t.db = try store.open(.project, path, .read_write, &refusal);
    }

    fn deinit(t: *TestDb) void {
        t.db.close();
        t.tmp.cleanup();
    }
};

const NET_PURE_CANONICAL =
    \\# net pure-add
    \\
    \\## Purpose
    \\
    \\Add one to each input number.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| a | - | input |
    \\| b | - | output |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| add | a | b | lua | increment |
    \\
    \\## Code
    \\
    \\```lua add.run
    \\return {b = {tok.a + 1}}
    \\```
    \\
;

const NET_PURE_NON_CANONICAL =
    \\# net pure-add
    \\
    \\## Purpose
    \\
    \\Add one to each input number.
    \\
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|:---|---:|---|
    \\|  a  |  -  |  input  |
    \\|  b  |  -  |  output  |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| add | a | b | lua | increment |
    \\
    \\## Code
    \\
    \\```lua add.run
    \\return {b = {tok.a + 1}}
    \\```
;

const NET_EFFECT =
    \\# net run-cmd
    \\
    \\## Purpose
    \\
    \\Run one shell command and move its result to done.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| job | 1 | command to run |
    \\| ran | 1 | command result |
    \\| done | - | finished |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| exec | job | ran | bash | run command |
    \\| finish | ran | done | lua | complete |
    \\
    \\## Code
    \\
    \\```lua exec.run
    \\return {cmd = tok.job.cmd, timeout = 30}
    \\```
    \\
    \\```lua exec.done
    \\return {ran = {{exit = res.exit, outcome = res.outcome, tail = res.tail}}}
    \\```
    \\
    \\```lua finish.run
    \\return {done = {tok.ran}}
    \\```
    \\
;

const NET_EFFECT_EDITED =
    \\# net run-cmd
    \\
    \\## Purpose
    \\
    \\Run one shell command and tag its result before finishing.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| job | 1 | command to run |
    \\| ran | 1 | command result |
    \\| done | - | finished |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| exec | job | ran | bash | run command |
    \\| finish | ran | done | lua | complete |
    \\
    \\## Code
    \\
    \\```lua exec.run
    \\return {cmd = tok.job.cmd, timeout = 60}
    \\```
    \\
    \\```lua exec.done
    \\return {ran = {{exit = res.exit, outcome = res.outcome, tail = res.tail, v = 2}}}
    \\```
    \\
    \\```lua finish.run
    \\return {done = {tok.ran}}
    \\```
    \\
;

const NET_TIMER =
    \\# net timer-step
    \\
    \\## Purpose
    \\
    \\Wait 10 seconds then move token to done.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| wait_in | 1 | waiting |
    \\| ticked | 1 | after timer |
    \\| done | - | completed |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| delay | wait_in | ticked | timer | wait 10s |
    \\| finish | ticked | done | lua | finish |
    \\
    \\## Code
    \\
    \\```lua delay.run
    \\return {seconds = 10}
    \\```
    \\
    \\```lua finish.run
    \\return {done = {tok.ticked}}
    \\```
    \\
;

fn run_script(
    arena: std.mem.Allocator,
    fake: *FakeCatalog,
    net_rt: net_helper.Runtime,
    script: []const u8,
) !codemode.Result {
    var stop = std.atomic.Value(bool).init(false);
    return codemode.run(testing.allocator, arena, fake.catalog(), script, .{
        .stop = &stop,
        .io = testing.io,
        .net = net_rt,
    });
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: check validates canonical round-trip and reports invalid refusals with lines" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCatalog = .{ .gpa = gpa };
    defer fake.deinit();

    const expected_digest = engine.digest_of(NET_PURE_CANONICAL);
    const script = try std.fmt.allocPrint(
        arena,
        \\local ok_r, ok_receipt = net{{check = [===[{s}]===]}}
        \\assert(ok_r.ok == true, "expected ok")
        \\assert(ok_r.text == [===[{s}]===], "expected canonical text")
        \\assert(ok_r.canonical == ok_r.text, "expected canonical alias")
        \\assert(ok_r.digest == "{s}", "digest mismatch: " .. tostring(ok_r.digest))
        \\assert(#ok_r.refusals == 0, "expected no refusals")
        \\assert(ok_receipt == ok_r.receipt, "receipt return mismatch")
        \\assert(ok_receipt:find("net check ok pure%-add", 1), ok_receipt)
        \\
        \\local bad_r, bad_receipt = net{{check = "# net bad\n\n## Places\n"}}
        \\assert(bad_r.ok == false, "expected refusal")
        \\assert(bad_r.digest == "", "expected empty digest on refusal")
        \\assert(#bad_r.refusals >= 1, "expected at least one refusal")
        \\assert(bad_r.refusals[1].line == 3, "bad line: " .. tostring(bad_r.refusals[1].line))
        \\assert(bad_r.text:find("bad%.md:3:", 1), bad_r.text)
        \\assert(bad_receipt:find("net check refused", 1), bad_receipt)
        \\return ok_r.digest .. "|" .. tostring(bad_r.refusals[1].line)
    ,
        .{ NET_PURE_NON_CANONICAL, NET_PURE_CANONICAL, &expected_digest },
    );

    // Works even with no project.db attached.
    const res = try run_script(arena, &fake, .{}, script);
    try testing.expect(!res.failed);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s}|3", .{&expected_digest}),
        std.mem.trim(u8, res.text, "\n"),
    );
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: start runs pure Lua firings, status reads marking, and list summarizes runs" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCatalog = .{ .gpa = gpa };
    defer fake.deinit();
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var clk: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };

    const script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{start = [===[{s}]===], tokens = {{a = {{10, 20}}}}}}
        \\assert(s.run and #s.run > 0, "expected run id")
        \\assert(#s.digest == 64, "expected 64-hex digest")
        \\assert(s.state == "ended", "expected ended, got " .. tostring(s.state))
        \\assert(s.places.a == 0 and s.places.b == 2, "unexpected places")
        \\assert(#s.open == 0, "expected no open ops")
        \\assert(s.text:find("state=ended", 1), s.text)
        \\
        \\local st = net{{status = s.run}}
        \\assert(st.run == s.run and st.state == "ended" and st.digest == s.digest)
        \\assert(st.places.a == 0 and st.places.b == 2)
        \\assert(st.error == nil, "expected no error")
        \\
        \\local ls = net{{list = true}}
        \\assert(ls.count == 1, "expected 1 listed run")
        \\local r1 = ls.runs[1]
        \\assert(r1.run == s.run and r1.name == "pure-add" and r1.state == "ended")
        \\assert(ls.text:find(s.run, 1) and ls.text:find("pure%-add", 1), ls.text)
        \\return s.state .. ":" .. tostring(ls.count)
    ,
        .{NET_PURE_CANONICAL},
    );

    const res = try run_script(arena, &fake, .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
    }, script);
    try testing.expect(!res.failed);
    try testing.expectEqualStrings("ended:1", std.mem.trim(u8, res.text, "\n"));
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: pause, step, resume, and stop control a live run" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCatalog = .{ .gpa = gpa };
    defer fake.deinit();
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var clk: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };

    const start_and_pause = try std.fmt.allocPrint(
        arena,
        \\local s = net{{start = [===[{s}]===], tokens = {{wait_in = {{true}}}}}}
        \\assert(s.state == "running", "expected running, got " .. tostring(s.state))
        \\assert(#s.open == 1 and s.open[1].handler == "timer", "expected open timer")
        \\local p = net{{pause = s.run}}
        \\assert(p.state == "paused", "expected paused, got " .. tostring(p.state))
        \\assert(p.text:find("state=paused", 1), p.text)
        \\-- Step before timer deadline: idle, remains paused.
        \\local st1 = net{{step = s.run}}
        \\assert(st1.state == "paused", "expected paused after idle step")
        \\assert(st1.progress == "idle", "expected idle, got " .. tostring(st1.progress))
        \\return s.run
    ,
        .{NET_TIMER},
    );
    const r1 = try run_script(arena, &fake, .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
    }, start_and_pause);
    try testing.expect(!r1.failed);
    const run_id = std.mem.trim(u8, r1.text, "\n");

    // Advance the injected clock past the 10s timer deadline; step while paused fires finish.
    clk.wall += 15_000;
    const step_after_deadline = try std.fmt.allocPrint(
        arena,
        \\local st2 = net{{step = "{s}"}}
        \\assert(st2.progress == "fired", "got progress: " .. tostring(st2.progress))
        \\assert(st2.state == "paused", "got state: " .. tostring(st2.state))
        \\assert(st2.places.done == 1 and #st2.open == 0)
        \\-- Resume finishes the run because nothing left can fire.
        \\local rs = net{{resume = "{s}"}}
        \\assert(rs.state == "ended", "expected ended on resume, got " .. tostring(rs.state))
        \\return rs.state
    ,
        .{ run_id, run_id },
    );
    const r2 = try run_script(arena, &fake, .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
    }, step_after_deadline);
    try testing.expect(!r2.failed);
    try testing.expectEqualStrings("ended", std.mem.trim(u8, r2.text, "\n"));

    // Start a second timer run and stop it.
    const stop_script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{start = [===[{s}]===], tokens = {{wait_in = {{true}}}}}}
        \\assert(s.state == "running")
        \\local sp = net{{stop = s.run}}
        \\assert(sp.state == "stopped", "expected stopped, got " .. tostring(sp.state))
        \\assert(sp.text:find("state=stopped", 1), sp.text)
        \\-- Stopping an already stopped run raises.
        \\local ok, err = pcall(net, {{stop = s.run}})
        \\assert(not ok and tostring(err):find("cannot stop", 1), tostring(err))
        \\return sp.state
    ,
        .{NET_TIMER},
    );
    const r3 = try run_script(arena, &fake, .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
    }, stop_script);
    try testing.expect(!r3.failed);
    try testing.expectEqualStrings("stopped", std.mem.trim(u8, r3.text, "\n"));
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: edit accepts matching digest and refuses stale digest or invalid text" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCatalog = .{ .gpa = gpa };
    defer fake.deinit();
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var clk: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };

    const script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{start = [===[{s}]===], tokens = {{job = {{{{cmd = "echo hi"}}}}}}}}
        \\local old_digest = s.digest
        \\
        \\-- Stale digest is refused without changing state.
        \\local stale = net{{edit = s.run, text = [===[{s}]===], base = string.rep("0", 64)}}
        \\assert(stale.ok == false, "expected stale refusal")
        \\assert(stale.digest == old_digest, "digest should stay unchanged")
        \\assert(stale.text:find("stale edit", 1), stale.text)
        \\
        \\-- Matching digest succeeds and advances the digest.
        \\local ok_ed = net{{edit = s.run, text = [===[{s}]===], base = old_digest}}
        \\assert(ok_ed.ok == true, "expected edit ok: " .. tostring(ok_ed.text))
        \\assert(ok_ed.digest ~= old_digest and #ok_ed.digest == 64)
        \\assert(ok_ed.text:find("edited", 1), ok_ed.text)
        \\
        \\-- Reusing old_digest after a successful edit is now stale.
        \\local stale2 = net{{edit = s.run, text = [===[{s}]===], base = old_digest}}
        \\assert(stale2.ok == false and stale2.digest == ok_ed.digest)
        \\
        \\-- Invalid markdown edit returns ok=false with line refusals.
        \\local bad = net{{
        \\  edit = s.run,
        \\  text = "# net run-cmd\n\n## Places\n",
        \\  base = ok_ed.digest,
        \\}}
        \\assert(bad.ok == false and #bad.refusals >= 1 and bad.refusals[1].line == 3)
        \\return "ok"
    ,
        .{ NET_EFFECT, NET_EFFECT_EDITED, NET_EFFECT_EDITED, NET_EFFECT },
    );

    const res = try run_script(arena, &fake, .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
    }, script);
    try testing.expect(!res.failed);
    try testing.expectEqualStrings("ok", std.mem.trim(u8, res.text, "\n"));
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: refuses unknown, missing, and conflicting action arguments" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCatalog = .{ .gpa = gpa };
    defer fake.deinit();

    // Static check catches unknown literal field before execution.
    const static_res = try run_script(arena, &fake, .{}, "return net{bogus = 1}");
    try testing.expect(static_res.failed);
    try testing.expect(std.mem.find(u8, static_res.text, "unknown field bogus") != null);

    // Runtime checks catch dynamic unknown field, missing action, conflicting actions, and bad aux.
    const runtime_script =
        \\local function err_of(tbl)
        \\  local ok, err = pcall(net, tbl)
        \\  assert(not ok, "expected refusal")
        \\  return tostring(err)
        \\end
        \\local e1 = err_of({bogus = 1})
        \\assert(e1:find("unknown field bogus", 1), e1)
        \\local e2 = err_of({})
        \\assert(e2:find("choose one action", 1), e2)
        \\local e3 = err_of({check = "# net a", list = true})
        \\assert(e3:find("conflicting actions", 1), e3)
        \\local e4 = err_of({list = true, tokens = {}})
        \\assert(e4:find("tokens is only valid with start", 1), e4)
        \\local e5 = err_of({list = false})
        \\assert(e5:find("list must be true", 1), e5)
        \\local e6 = err_of({list = true})
        \\assert(e6:find("project database is not available", 1), e6)
        \\assert(signature("net"):find("net{check=TEXT}", 1, true), signature("net"))
        \\return "all_refused"
    ;
    const runtime_res = try run_script(arena, &fake, .{}, runtime_script);
    try testing.expect(!runtime_res.failed);
    try testing.expectEqualStrings("all_refused", std.mem.trim(u8, runtime_res.text, "\n"));
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: effect-bearing net persists across reopen and drives bash handler to end" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCatalog = .{ .gpa = gpa, .bash_exit = 0, .bash_output = "hello net\n" };
    defer fake.deinit();
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var clk: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };

    const workspace = try std.Io.Dir.cwd().realPathFileAlloc(
        testing.io,
        try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{&tdb.tmp.sub_path}),
        arena,
    );

    // 1. Start effect-bearing net: bash transition begins and stays open durably.
    const start_script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{start = [===[{s}]===], tokens = {{job = {{{{cmd = "echo hello net"}}}}}}}}
        \\assert(s.state == "running", "expected running, got " .. tostring(s.state))
        \\assert(s.places.job == 0 and s.places.ran == 0 and s.places.done == 0)
        \\assert(#s.open == 1 and s.open[1].transition == "exec" and s.open[1].handler == "bash")
        \\assert(s.open[1].id == s.run .. ".1")
        \\return s.run
    ,
        .{NET_EFFECT},
    );
    const r1 = try run_script(arena, &fake, .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
        .io = testing.io,
        .workspace = workspace,
    }, start_script);
    try testing.expect(!r1.failed);
    const run_id = std.mem.trim(u8, r1.text, "\n");
    try testing.expectEqual(@as(u32, 0), fake.bash_calls);

    // 2. Close and reopen project.db from disk: status recovers the open operation intact.
    try tdb.reopen();
    const status_script = try std.fmt.allocPrint(
        arena,
        \\local st = net{{status = "{s}"}}
        \\assert(st.state == "running", "expected running after reopen")
        \\assert(#st.open == 1 and st.open[1].id == "{s}.1" and st.open[1].handler == "bash")
        \\assert(st.text:find("op {s}.1 exec %(bash%)", 1), st.text)
        \\return st.open[1].id
    ,
        .{ run_id, run_id, run_id },
    );
    const r2 = try run_script(arena, &fake, .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
        .io = testing.io,
        .workspace = workspace,
    }, status_script);
    try testing.expect(!r2.failed);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s}.1", .{run_id}),
        std.mem.trim(u8, r2.text, "\n"),
    );

    // 3. Drive the recovered run through the live bash catalog: settles exec, fires finish, ends.
    const drive_script = try std.fmt.allocPrint(
        arena,
        \\local d = net{{drive = "{s}"}}
        \\assert(d.settled == 1, "expected 1 settled op, got " .. tostring(d.settled))
        \\assert(d.state == "ended", "expected ended after drive, got " .. tostring(d.state))
        \\assert(d.places.done == 1 and #d.open == 0)
        \\assert(d.text:find("state=ended", 1) and d.text:find("settled=1", 1), d.text)
        \\return d.state .. ":" .. tostring(d.settled)
    ,
        .{run_id},
    );
    const r3 = try run_script(arena, &fake, .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
        .io = testing.io,
        .workspace = workspace,
    }, drive_script);
    try testing.expect(!r3.failed);
    try testing.expectEqualStrings("ended:1", std.mem.trim(u8, r3.text, "\n"));
    try testing.expectEqual(@as(u32, 1), fake.bash_calls);
    try testing.expect(std.mem.find(u8, fake.last_args, "echo hello net") != null);
}
