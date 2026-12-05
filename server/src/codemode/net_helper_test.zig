//! Tests for the `net{}` codemode helper (server/src/codemode/net_helper.zig): validation,
//! canonical round-trip, durable start/status/list, pause/step/resume/stop, digest-fenced edit,
//! argument refusal, and effect-bearing net execution + recovery across DB reopen.
const std = @import("std");
const testing = std.testing;
const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");
const helpers = @import("helpers.zig");
const net_helper = @import("net_helper.zig");
const seam = @import("../runner/agent.zig");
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

const StubCoordination = struct {
    gpa: std.mem.Allocator,
    calls: u32 = 0,
    last_helper: ?helpers.Helper = null,
    last_args: []const u8 = "",
    msg_result: catalog_module.Result = .{ .text = "#42 to yw_peer: queued\n" },
    ask_result: catalog_module.Result = .{
        .text = "The user answered:\nQ: Ship?\nA: yes\n",
    },
    wait_result: catalog_module.Result = .{
        .text = "ended",
        .details_json = "{\"yw_a\":{\"id\":\"yw_a\",\"state\":\"ended\",\"reason\":\"pass\"}," ++
            "\"yw_b\":{\"id\":\"yw_b\",\"state\":\"ended\",\"reason\":\"issues\"}}",
    },

    fn deinit(self: *StubCoordination) void {
        if (self.last_args.len > 0) self.gpa.free(self.last_args);
    }

    fn coordination(self: *StubCoordination) helpers.Coordination {
        return .{ .context = self, .call = call };
    }

    fn call(
        context: *anyopaque,
        arena: std.mem.Allocator,
        helper: helpers.Helper,
        args_json: []const u8,
        _: *const std.atomic.Value(bool),
        _: ?i64,
    ) std.mem.Allocator.Error!catalog_module.Result {
        _ = arena;
        const self: *StubCoordination = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.last_helper = helper;
        if (self.last_args.len > 0) self.gpa.free(self.last_args);
        self.last_args = try self.gpa.dupe(u8, args_json);
        return switch (helper) {
            .msg => self.msg_result,
            .ask_user => self.ask_result,
            .wait => self.wait_result,
            else => .{ .text = "unexpected helper", .failed = true },
        };
    }
};

const GateRecorder = struct {
    answer: seam.GateResult = .allow,
    calls: u32 = 0,
    last_name: [32]u8 = @splat(0),
    last_name_len: usize = 0,
    last_args: [512]u8 = @splat(0),
    last_args_len: usize = 0,

    fn gate(self: *GateRecorder) seam.Gate {
        return .{ .context = self, .check_fn = check };
    }

    fn name(self: *const GateRecorder) []const u8 {
        return self.last_name[0..self.last_name_len];
    }

    fn check(context: ?*anyopaque, call_info: seam.ToolCall) seam.GateResult {
        const self: *GateRecorder = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        self.last_name_len = @min(call_info.name.len, self.last_name.len);
        @memcpy(
            self.last_name[0..self.last_name_len],
            call_info.name[0..self.last_name_len],
        );
        self.last_args_len = @min(call_info.args.len, self.last_args.len);
        @memcpy(
            self.last_args[0..self.last_args_len],
            call_info.args[0..self.last_args_len],
        );
        return self.answer;
    }
};

const NET_MSG =
    \\# net send-msg
    \\
    \\## Purpose
    \\
    \\Send one message and verify its typed receipt.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| inbox | 1 | payload |
    \\| done | - | sent receipt |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| notify | inbox | done | msg | send message |
    \\
    \\## Code
    \\
    \\```lua notify.run
    \\return {text = tok.inbox.text, to = tok.inbox.to}
    \\```
    \\
    \\```lua notify.done
    \\return {done = {{
    \\  outcome = res.outcome,
    \\  id = res.id,
    \\  state = res.state,
    \\  tail = res.tail or "",
    \\}}}
    \\```
    \\
;

const NET_MSG_UNKNOWN_ARG =
    \\# net bad-msg-arg
    \\
    \\## Purpose
    \\
    \\Return an unknown handler argument to verify refusal.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| inbox | 1 | payload |
    \\| done | - | sent receipt |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| notify | inbox | done | msg | send message |
    \\
    \\## Code
    \\
    \\```lua notify.run
    \\return {text = tok.inbox, bogus = 1}
    \\```
    \\
;

const NET_ASK_USER =
    \\# net ask-decision
    \\
    \\## Purpose
    \\
    \\Ask one question and record the answer.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| prompt | 1 | question |
    \\| done | - | answer |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| ask | prompt | done | ask_user | prompt user |
    \\
    \\## Code
    \\
    \\```lua ask.run
    \\return {question = tok.prompt.q, choices = tok.prompt.choices}
    \\```
    \\
    \\```lua ask.done
    \\return {done = {{
    \\  outcome = res.outcome,
    \\  answer = res.answer,
    \\  tail = res.tail or "",
    \\}}}
    \\```
    \\
;

const NET_WAIT =
    \\# net wait-workers
    \\
    \\## Purpose
    \\
    \\Wait for worker runs and record their ended statuses.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| pending | 1 | run ids |
    \\| done | - | wait result |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| join | pending | done | wait | await workers |
    \\
    \\## Code
    \\
    \\```lua join.run
    \\return {runs = tok.pending}
    \\```
    \\
    \\```lua join.done
    \\return {done = {{outcome = res.outcome, ended = res.ended}}}
    \\```
    \\
;

const NET_TIMER_CHECK_AT =
    \\# net timer-drive
    \\
    \\## Purpose
    \\
    \\Wait 10 seconds and check res.at on settlement.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| wait_in | 1 | waiting |
    \\| done | - | settled timestamp |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| delay | wait_in | done | timer | wait 10s |
    \\
    \\## Code
    \\
    \\```lua delay.run
    \\return {seconds = 10}
    \\```
    \\
    \\```lua delay.done
    \\return {done = {{at = res.at}}}
    \\```
    \\
;

fn run_script(
    arena: std.mem.Allocator,
    fake: *FakeCatalog,
    net_rt: net_helper.Runtime,
    script: []const u8,
) !codemode.Result {
    return run_script_with(arena, fake, null, net_rt, script);
}

fn run_script_with(
    arena: std.mem.Allocator,
    fake: *FakeCatalog,
    coord: ?helpers.Coordination,
    net_rt: net_helper.Runtime,
    script: []const u8,
) !codemode.Result {
    var stop = std.atomic.Value(bool).init(false);
    return codemode.run(testing.allocator, arena, fake.catalog(), script, .{
        .stop = &stop,
        .io = testing.io,
        .coordination = coord,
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
        \\assert(st.tokens and st.tokens.a == nil and #st.tokens.b == 2, st.text)
        \\assert(st.tokens.b[1] == "11" and st.tokens.b[2] == "21")
        \\assert(st.text:find("\n  b[1] = 11\n  b[2] = 21", 1, true), st.text)
        \\
        \\local ls = net{{list = true}}
        \\assert(ls.count == 1, "expected 1 listed run")
        \\local r1 = ls.runs[1]
        \\assert(r1.run == s.run and r1.name == "pure-add" and r1.state == "ended")
        \\assert(ls.text:find(s.run, 1) and ls.text:find("pure%-add", 1), ls.text)
        \\local source = [===[{s}]===]
        \\local limits = "## Limits\n\n| limit | value |\n|---|---|\n| token_bytes | 2 |\n\n"
        \\local md = source:gsub("## Places", limits .. "## Places")
        \\local b = net{{start=md, tokens={{b={{11,21}}}}}}
        \\assert(b.places.b == 2 and #b.tokens.b == 1 and b.tokens.b[1] == "11")
        \\assert(b.text:find("\n  b[1] = 11\n  b: 1 omitted", 1, true), b.text)
        \\return s.state .. ":" .. tostring(ls.count)
    ,
        .{ NET_PURE_CANONICAL, NET_PURE_CANONICAL },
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
        \\assert(signature("net"):find("places, tokens, open", 1, true), signature("net"))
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

// no reference test: git -C /Users/vallahor/projects/odin/ymir grep -n net_drive a0301b53d
// -- src (none: the reference has no background net drive, so no second driver of a run)
test "net helper: a run that another driver holds is not driven again" {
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
    const started = try engine.start(
        gpa,
        arena,
        tdb.db,
        "nr_claimed",
        NET_EFFECT,
        &.{.{ .place = "job", .token = "{cmd = \"echo hello net\"}" }},
        "tester",
        clk.wall,
    );
    var run = switch (started) {
        .run => |r| r,
        .refused, .failed => return error.TestUnexpectedResult,
    };
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    _ = try engine.round(&run, gpa, tdb.db, clk.wall, &began);
    try testing.expectEqual(@as(usize, 1), run.ops.items.len);
    const net_rt: net_helper.Runtime = .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
        .io = testing.io,
        .catalog = fake.catalog(),
        .workspace = workspace,
    };
    var stop: std.atomic.Value(bool) = .init(false);

    // Another driver (a background job) holds the run: no drive runs its bash op.
    const held = (try net_helper.claim_run(tdb.db, "nr_claimed", clk.wall)) orelse
        return error.TestUnexpectedResult;
    try testing.expectError(error.RunBusy, net_helper.drive_run(
        gpa,
        arena,
        tdb.db,
        net_rt,
        null,
        &stop,
        "nr_claimed",
        .background,
    ));
    const script = try run_script(arena, &fake, net_rt, "net{drive = \"nr_claimed\"}");
    try testing.expect(script.failed);
    try testing.expect(std.mem.find(
        u8,
        script.text,
        "net: run \"nr_claimed\" has another drive now; drive it again later",
    ) != null);
    try testing.expectEqual(@as(u32, 0), fake.bash_calls);
    try testing.expect((try net_helper.claim_run(tdb.db, "nr_claimed", clk.wall)) == null);

    // The holder ends: the next drive claims the run and settles the op once.
    held.release();
    const outcome = try net_helper.drive_run(
        gpa,
        arena,
        tdb.db,
        net_rt,
        null,
        &stop,
        "nr_claimed",
        .background,
    );
    try testing.expectEqual(@as(u32, 1), outcome.settled);
    try testing.expectEqual(@as(u32, 1), fake.bash_calls);
    const again = (try net_helper.claim_run(tdb.db, "nr_claimed", clk.wall)) orelse
        return error.TestUnexpectedResult;
    again.release();
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: drive runs msg, ask_user, wait, and timer through Coordination and clock" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCatalog = .{ .gpa = gpa };
    defer fake.deinit();
    var stub: StubCoordination = .{ .gpa = gpa };
    defer stub.deinit();
    var gate: GateRecorder = .{ .answer = .allow };
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var clk: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };

    const net_rt: net_helper.Runtime = .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
        .io = testing.io,
        .gate = gate.gate(),
    };

    // 1. msg handler routes through Coordination + NestedPolicy and settles with typed receipt.
    const msg_script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{
        \\  start = [===[{s}]===],
        \\  tokens = {{inbox = {{{{text = "ready", to = "yw_peer"}}}}}},
        \\}}
        \\assert(s.state == "running" and #s.open == 1 and s.open[1].handler == "msg")
        \\local d = net{{drive = s.run}}
        \\assert(d.settled == 1, "msg settled=" .. tostring(d.settled))
        \\assert(d.state == "ended" and d.places.done == 1 and #d.open == 0)
        \\return s.run
    ,
        .{NET_MSG},
    );
    const msg_res = try run_script_with(arena, &fake, stub.coordination(), net_rt, msg_script);
    try testing.expect(!msg_res.failed);
    const msg_run_id = std.mem.trim(u8, msg_res.text, "\n");
    try testing.expectEqual(@as(u32, 1), gate.calls);
    try testing.expectEqualStrings("msg", gate.name());
    try testing.expectEqual(@as(u32, 1), stub.calls);
    try testing.expectEqual(helpers.Helper.msg, stub.last_helper.?);
    try testing.expect(std.mem.find(u8, stub.last_args, "\"to\":\"yw_peer\"") != null);
    try testing.expect(std.mem.find(u8, stub.last_args, "\"text\":\"ready\"") != null);
    const msg_op_id = try arena.print("{s}.1", .{msg_run_id});
    try testing.expect(std.mem.find(u8, stub.last_args, msg_op_id) != null);
    var msg_run = try engine.recover(gpa, tdb.db, msg_run_id);
    defer msg_run.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), msg_run.tokens.items.len);
    try testing.expectEqualStrings(
        "{id = 42, outcome = \"ok\", state = \"queued\", tail = \"\"}",
        msg_run.tokens.items[0].text,
    );

    // 2. ask_user handler routes through Coordination + NestedPolicy and settles with answer.
    gate.calls = 0;
    stub.calls = 0;
    const ask_script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{
        \\  start = [===[{s}]===],
        \\  tokens = {{prompt = {{{{q = "Ship?", choices = {{"yes", "no"}}}}}}}},
        \\}}
        \\assert(s.state == "running" and #s.open == 1 and s.open[1].handler == "ask_user")
        \\local d = net{{drive = s.run}}
        \\assert(d.settled == 1, "ask_user settled=" .. tostring(d.settled))
        \\assert(d.state == "ended" and d.places.done == 1 and #d.open == 0)
        \\return s.run
    ,
        .{NET_ASK_USER},
    );
    const ask_res = try run_script_with(arena, &fake, stub.coordination(), net_rt, ask_script);
    try testing.expect(!ask_res.failed);
    const ask_run_id = std.mem.trim(u8, ask_res.text, "\n");
    try testing.expectEqual(@as(u32, 1), gate.calls);
    try testing.expectEqualStrings("ask_user", gate.name());
    try testing.expectEqual(@as(u32, 1), stub.calls);
    try testing.expectEqual(helpers.Helper.ask_user, stub.last_helper.?);
    try testing.expect(std.mem.find(u8, stub.last_args, "\"Ship?\"") != null);
    try testing.expect(std.mem.find(u8, stub.last_args, "\"yes\"") != null);
    var ask_run = try engine.recover(gpa, tdb.db, ask_run_id);
    defer ask_run.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), ask_run.tokens.items.len);
    try testing.expectEqualStrings(
        "{answer = \"yes\", outcome = \"ok\", tail = \"\"}",
        ask_run.tokens.items[0].text,
    );

    // 3. wait handler routes through Coordination without policy gate and settles with ended list.
    gate.calls = 0;
    stub.calls = 0;
    const wait_script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{
        \\  start = [===[{s}]===],
        \\  tokens = {{pending = {{{{"yw_a", "yw_b"}}}}}},
        \\}}
        \\assert(s.state == "running" and #s.open == 1 and s.open[1].handler == "wait")
        \\local d = net{{drive = s.run}}
        \\assert(d.settled == 1, "wait settled=" .. tostring(d.settled))
        \\assert(d.state == "ended" and d.places.done == 1 and #d.open == 0)
        \\return s.run
    ,
        .{NET_WAIT},
    );
    const wait_res = try run_script_with(arena, &fake, stub.coordination(), net_rt, wait_script);
    try testing.expect(!wait_res.failed);
    const wait_run_id = std.mem.trim(u8, wait_res.text, "\n");
    try testing.expectEqual(@as(u32, 0), gate.calls);
    try testing.expectEqual(@as(u32, 1), stub.calls);
    try testing.expectEqual(helpers.Helper.wait, stub.last_helper.?);
    try testing.expect(std.mem.find(u8, stub.last_args, "\"yw_a\"") != null);
    try testing.expect(std.mem.find(u8, stub.last_args, "\"yw_b\"") != null);
    var wait_run = try engine.recover(gpa, tdb.db, wait_run_id);
    defer wait_run.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), wait_run.tokens.items.len);
    try testing.expectEqualStrings(
        "{ended = {{run = \"yw_a\", status = \"pass\"}, {run = \"yw_b\", status = \"issues\"}}, " ++
            "outcome = \"ok\"}",
        wait_run.tokens.items[0].text,
    );

    // 4. timer handler waits until deadline and settles with {at = N} via engine.tick on drive.
    const timer_start = try std.fmt.allocPrint(
        arena,
        \\local s = net{{start = [===[{s}]===], tokens = {{wait_in = {{true}}}}}}
        \\assert(s.state == "running" and #s.open == 1 and s.open[1].handler == "timer")
        \\local early = net{{drive = s.run}}
        \\assert(early.settled == 0 and early.state == "running" and #early.open == 1)
        \\return s.run
    ,
        .{NET_TIMER_CHECK_AT},
    );
    const t1 = try run_script_with(arena, &fake, stub.coordination(), net_rt, timer_start);
    try testing.expect(!t1.failed);
    const timer_run_id = std.mem.trim(u8, t1.text, "\n");

    clk.wall += 10_000;
    const timer_drive = try std.fmt.allocPrint(
        arena,
        \\local d = net{{drive = "{s}"}}
        \\assert(d.settled == 1, "timer settled=" .. tostring(d.settled))
        \\assert(d.state == "ended" and d.places.done == 1 and #d.open == 0)
        \\return d.state
    ,
        .{timer_run_id},
    );
    const t2 = try run_script_with(arena, &fake, stub.coordination(), net_rt, timer_drive);
    try testing.expect(!t2.failed);
    var timer_run = try engine.recover(gpa, tdb.db, timer_run_id);
    defer timer_run.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), timer_run.tokens.items.len);
    try testing.expectEqualStrings("{at = 1700000010}", timer_run.tokens.items[0].text);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: drive settles policy refusal for msg and ask_user without running effect" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCatalog = .{ .gpa = gpa };
    defer fake.deinit();
    var stub: StubCoordination = .{ .gpa = gpa };
    defer stub.deinit();
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var clk: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };

    // msg denied by policy: settles with outcome="refused" and Coordination is never called.
    var msg_deny: GateRecorder = .{ .answer = .{ .deny = "Blocked: msg denied by policy" } };
    const msg_script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{
        \\  start = [===[{s}]===],
        \\  tokens = {{inbox = {{{{text = "secret", to = "parent"}}}}}},
        \\}}
        \\local d = net{{drive = s.run}}
        \\assert(d.settled == 1 and d.state == "ended" and d.places.done == 1)
        \\return s.run
    ,
        .{NET_MSG},
    );
    const r1 = try run_script_with(arena, &fake, stub.coordination(), .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
        .io = testing.io,
        .gate = msg_deny.gate(),
    }, msg_script);
    try testing.expect(!r1.failed);
    try testing.expectEqual(@as(u32, 1), msg_deny.calls);
    try testing.expectEqual(@as(u32, 0), stub.calls);
    var msg_run = try engine.recover(gpa, tdb.db, std.mem.trim(u8, r1.text, "\n"));
    defer msg_run.deinit(gpa);
    try testing.expectEqualStrings(
        "{id = 0, outcome = \"refused\", state = \"\", tail = \"Blocked: msg denied by policy\"}",
        msg_run.tokens.items[0].text,
    );

    // ask_user denied by policy: settles with outcome="refused" and Coordination is never called.
    var ask_deny: GateRecorder = .{ .answer = .{ .deny = "Blocked: ask denied by policy" } };
    const ask_script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{
        \\  start = [===[{s}]===],
        \\  tokens = {{prompt = {{{{q = "Proceed?", choices = {{}}}}}}}},
        \\}}
        \\local d = net{{drive = s.run}}
        \\assert(d.settled == 1 and d.state == "ended" and d.places.done == 1)
        \\return s.run
    ,
        .{NET_ASK_USER},
    );
    const r2 = try run_script_with(arena, &fake, stub.coordination(), .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
        .io = testing.io,
        .gate = ask_deny.gate(),
    }, ask_script);
    try testing.expect(!r2.failed);
    try testing.expectEqual(@as(u32, 1), ask_deny.calls);
    try testing.expectEqual(@as(u32, 0), stub.calls);
    var ask_run = try engine.recover(gpa, tdb.db, std.mem.trim(u8, r2.text, "\n"));
    defer ask_run.deinit(gpa);
    try testing.expectEqualStrings(
        "{answer = \"\", outcome = \"refused\", tail = \"Blocked: ask denied by policy\"}",
        ask_run.tokens.items[0].text,
    );
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: refuses unknown handler arguments at fire and in drive" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: FakeCatalog = .{ .gpa = gpa };
    defer fake.deinit();
    var stub: StubCoordination = .{ .gpa = gpa };
    defer stub.deinit();
    var gate: GateRecorder = .{ .answer = .allow };
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var clk: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };

    const net_rt: net_helper.Runtime = .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "tester",
        .clock = clk.clock(),
        .io = testing.io,
        .gate = gate.gate(),
    };

    // 1. Unknown argument returned by T.run fails the run before opening an op.
    const bad_fire_script = try std.fmt.allocPrint(
        arena,
        \\local s = net{{start = [===[{s}]===], tokens = {{inbox = {{"hi"}}}}}}
        \\assert(s.state == "failed", "expected failed, got " .. tostring(s.state))
        \\assert(#s.open == 0)
        \\assert(s.error and s.error:find('unknown argument "bogus" of msg', 1, true), s.error)
        \\return s.error
    ,
        .{NET_MSG_UNKNOWN_ARG},
    );
    const r1 = try run_script_with(arena, &fake, stub.coordination(), net_rt, bad_fire_script);
    try testing.expect(!r1.failed);
    try testing.expectEqual(@as(u32, 0), stub.calls);

    // 2. Stored open op with an unknown argument is refused by drive_one_op via parse_op_args.
    const start_valid = try std.fmt.allocPrint(
        arena,
        \\local s = net{{
        \\  start = [===[{s}]===],
        \\  tokens = {{inbox = {{{{text = "hi", to = "parent"}}}}}},
        \\}}
        \\assert(s.state == "running" and #s.open == 1)
        \\return s.run
    ,
        .{NET_MSG},
    );
    const r2 = try run_script_with(arena, &fake, stub.coordination(), net_rt, start_valid);
    try testing.expect(!r2.failed);
    const run_id = std.mem.trim(u8, r2.text, "\n");

    // Inject an unknown key into the stored fired event's args literal before driving.
    var upd = try tdb.db.prepare(
        "UPDATE net_event SET data = replace(data, " ++
            "'\"args\":\"{', '\"args\":\"{extra = 1, ') " ++
            "WHERE run = ?1 AND kind = 'fired'",
    );
    defer upd.finalize();
    try upd.bind_text(1, run_id);
    _ = try upd.step();

    const drive_bad = try std.fmt.allocPrint(
        arena,
        \\local d = net{{drive = "{s}"}}
        \\assert(d.settled == 1, "expected 1 settled refusal, got " .. tostring(d.settled))
        \\assert(d.state == "ended" and d.places.done == 1)
        \\return d.state
    ,
        .{run_id},
    );
    const r3 = try run_script_with(arena, &fake, stub.coordination(), net_rt, drive_bad);
    try testing.expect(!r3.failed);
    try testing.expectEqual(@as(u32, 0), stub.calls);
    try testing.expectEqual(@as(u32, 0), gate.calls);
    var bad_run = try engine.recover(gpa, tdb.db, run_id);
    defer bad_run.deinit(gpa);
    try testing.expectEqualStrings(
        "{id = 0, outcome = \"refused\", state = \"\", " ++
            "tail = \"unknown argument \\\"extra\\\" of msg\"}",
        bad_run.tokens.items[0].text,
    );
}

const NET_WORKER =
    \\# net worker-bg
    \\
    \\## Purpose
    \\
    \\Start a worker for background drive safety tests.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| job | 1 | task |
    \\| done | - | result |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| run_w | job | done | worker | spawn worker |
    \\
    \\## Code
    \\
    \\```lua run_w.run
    \\return {task = tok.job.task}
    \\```
    \\
    \\```lua run_w.done
    \\return {done = {{outcome = res.outcome, status = res.status}}}
    \\```
    \\
;

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "net helper: background drive_run leaves worker ops open without touching Coordinator" {
    const Coordinator = @import("../workers/tools.zig");
    const requests = @import("../workers/requests.zig");

    const StubControl = struct {
        calls: u32 = 0,
        fn request(
            ctx: *anyopaque,
            _: std.mem.Allocator,
            _: requests.Request,
        ) Coordinator.RequestError!requests.Reply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return .{ .ok = true };
        }
    };

    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tdb = try TestDb.init();
    defer tdb.deinit();
    var clk: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };
    var gate: GateRecorder = .{ .answer = .allow };
    var stub_control: StubControl = .{};
    var coord: Coordinator = .{
        .db = tdb.db,
        .planner_db = tdb.db,
        .io = testing.io,
        .control = .{ .context = &stub_control, .request_fn = StubControl.request },
        .clock = clk.clock(),
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = "/tmp" },
        .seed = 1,
    };

    const started = try engine.start(
        gpa,
        arena,
        tdb.db,
        "nr_bg_worker",
        NET_WORKER,
        &.{.{ .place = "job", .token = "{task = \"fix\"}" }},
        "sup:s_1",
        clk.wall,
    );
    var run = switch (started) {
        .run => |r| r,
        .refused, .failed => return error.TestUnexpectedResult,
    };
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    _ = try engine.round(&run, gpa, tdb.db, clk.wall, &began);
    try testing.expectEqual(@as(usize, 1), run.ops.items.len);

    const net_rt: net_helper.Runtime = .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "sup:s_1",
        .clock = clk.clock(),
        .io = testing.io,
        .gate = gate.gate(),
        .coordinator = &coord,
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const outcome = try net_helper.drive_run(
        gpa,
        arena,
        tdb.db,
        net_rt,
        null,
        &stop,
        "nr_bg_worker",
        .background,
    );
    try testing.expect(!outcome.advanced);
    try testing.expect(outcome.left_open_worker);
    try testing.expectEqual(@as(u32, 0), gate.calls);
    try testing.expectEqual(@as(u32, 0), stub_control.calls);
    try testing.expectEqual(@as(u64, 0), coord.counter);

    var after_bg = try engine.recover(gpa, tdb.db, "nr_bg_worker");
    defer after_bg.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), after_bg.ops.items.len);

    // The loop thread later drives the open worker op between turns via `.loop_only`.
    const loop_outcome = try net_helper.drive_run(
        gpa,
        arena,
        tdb.db,
        net_rt,
        null,
        &stop,
        "nr_bg_worker",
        .loop_only,
    );
    try testing.expect(!loop_outcome.left_open_worker);
    try testing.expectEqual(@as(u32, 1), gate.calls);
}

test "net helper: background drive_run refuses ask_user at once without a user card" {
    const ask_card = @import("../runner/ask_card.zig");
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var clk: clock_module.FakeClock = .{ .wall = 7_000 };
    const start_tok = [_]engine.StartToken{
        .{ .place = "prompt", .token = "{q = \"Continue?\"}" },
    };
    const started = try engine.start(
        gpa,
        arena,
        tdb.db,
        "nr_bg_ask",
        NET_ASK_USER,
        &start_tok,
        "yw_worker",
        clk.wall,
    );
    var run = switch (started) {
        .run => |r| r,
        else => return error.TestUnexpectedResult,
    };
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    _ = try engine.round(&run, gpa, tdb.db, clk.wall, &began);
    try testing.expectEqual(@as(usize, 1), run.ops.items.len);

    const net_rt: net_helper.Runtime = .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "yw_worker",
        .clock = clk.clock(),
        .io = testing.io,
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const outcome = try net_helper.drive_run(
        gpa,
        arena,
        tdb.db,
        net_rt,
        null,
        &stop,
        "nr_bg_ask",
        .background,
    );
    try testing.expectEqual(@as(u32, 1), outcome.settled);
    try testing.expectEqual(engine.RunState.ended, outcome.state);

    var after = try engine.recover(gpa, tdb.db, "nr_bg_ask");
    defer after.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), after.tokens.items.len);
    const tok_text = after.tokens.items[0].text;
    try testing.expect(std.mem.find(u8, tok_text, "outcome = \"refused\"") != null);
    try testing.expect(std.mem.find(u8, tok_text, ask_card.NO_CARD) != null);
}

test "net helper: starting a net at LIVE_RUNS_MAX returns the refusal text" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tdb = try TestDb.init();
    defer tdb.deinit();

    var clk: clock_module.FakeClock = .{ .wall = 8_000 };
    var fake: FakeCatalog = .{ .gpa = gpa };
    const net_rt: net_helper.Runtime = .{
        .db = tdb.db,
        .gpa = gpa,
        .owner = "sup:s_1",
        .clock = clk.clock(),
        .io = testing.io,
    };

    var first_run: []const u8 = "";
    var idx: u32 = 0;
    while (idx < nets.store.LIVE_RUNS_MAX) : (idx += 1) {
        const start_script = try std.fmt.allocPrint(
            arena,
            \\local s = net{{
            \\  start = [===[{s}]===],
            \\  tokens = {{prompt = {{{{q = "Q{d}"}}}}}},
            \\}}
            \\return s.run
        ,
            .{ NET_ASK_USER, idx },
        );
        const res = try run_script(arena, &fake, net_rt, start_script);
        try testing.expect(!res.failed);
        if (idx == 0) first_run = try arena.dupe(u8, std.mem.trim(u8, res.text, "\n"));
    }

    // Starting the 17th live run refuses with the caller-visible refusal text.
    const over_script = try std.fmt.allocPrint(
        arena,
        \\return net{{
        \\  start = [===[{s}]===],
        \\  tokens = {{prompt = {{{{q = "Over"}}}}}},
        \\}}
    ,
        .{NET_ASK_USER},
    );
    const over_res = try run_script(arena, &fake, net_rt, over_script);
    try testing.expect(over_res.failed);
    try testing.expect(std.mem.find(
        u8,
        over_res.text,
        "net: too many live runs (at most 16)",
    ) != null);

    // Stopping one run frees a slot so a new start succeeds again.
    const stop_script = try std.fmt.allocPrint(
        arena,
        "net{{stop = \"{s}\"}}",
        .{first_run},
    );
    const stop_res = try run_script(arena, &fake, net_rt, stop_script);
    try testing.expect(!stop_res.failed);
    const after_res = try run_script(arena, &fake, net_rt, over_script);
    try testing.expect(!after_res.failed);
}

test "net helper: peer cross_read lock hides locked runs from list and refuses run ops" {
    const workers_db = @import("../workers/db.zig");
    const Coordinator = @import("../workers/tools.zig");
    const requests = @import("../workers/requests.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.ymir/local/sessions/s_two");
    try tmp.dir.createDirPath(io, "repo/.ymir/local/sessions/s_three");
    try tmp.dir.createDirPath(io, "global");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.ymir/local/sessions/s_two/settings.json",
        .data = "{\"cross_read\":false}",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "global/settings.json",
        .data = "{}",
    });

    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ base, "repo" });
    const project_path = try std.fs.path.joinZ(arena, &.{ root, ".ymir", "local", "project.db" });
    const planner_path = try std.fs.path.joinZ(arena, &.{ root, ".ymir", "local", "planner.db" });
    const global_file = try std.fs.path.join(arena, &.{ base, "global", "settings.json" });

    var p_refusal: store.Refusal = .{};
    var project_db = try store.open(.project, project_path, .read_write, &p_refusal);
    defer project_db.close();
    var pl_refusal: store.Refusal = .{};
    var planner_db = try store.open(.planner, planner_path, .read_write, &pl_refusal);
    defer planner_db.close();

    try workers_db.run_put(project_db, gpa, &.{
        .id = "yw_two",
        .parent = "sup:s_two",
        .state = .done,
    }, "s_two", "worker-of-locked-session");

    var clk: clock_module.FakeClock = .{ .wall = 9_000 };
    const start_tok = [_]engine.StartToken{
        .{ .place = "prompt", .token = "{q = \"secret-question\"}" },
    };
    const seed = struct {
        fn add(
            db: store.Db,
            alloc: std.mem.Allocator,
            id: []const u8,
            owner: []const u8,
            tok: []const engine.StartToken,
            at: i64,
        ) ![]const u8 {
            const started = try engine.start(
                alloc,
                alloc,
                db,
                id,
                NET_ASK_USER,
                tok,
                owner,
                at,
            );
            var run = switch (started) {
                .run => |r| r,
                else => return error.TestUnexpectedResult,
            };
            defer run.deinit(alloc);
            return try alloc.dupe(u8, &run.digest);
        }
    }.add;

    const digest_two = try seed(project_db, arena, "nr_two", "sup:s_two", &start_tok, 100);
    _ = try seed(project_db, arena, "nr_wtwo", "yw_two", &start_tok, 200);
    _ = try seed(project_db, arena, "nr_three", "sup:s_three", &start_tok, 300);
    _ = try seed(project_db, arena, "nr_one", "sup:s_one", &start_tok, 400);

    const NoopControl = struct {
        fn request(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: requests.Request,
        ) Coordinator.RequestError!requests.Reply {
            return .{ .ok = true };
        }
    };
    var noop_control: NoopControl = .{};
    var coord: Coordinator = .{
        .db = project_db,
        .planner_db = planner_db,
        .control = .{ .context = &noop_control, .request_fn = NoopControl.request },
        .clock = clk.clock(),
        .caller = .{ .id = "sup:s_one", .session = "s_one", .cwd = root },
        .seed = 1,
        .io = io,
        .root = root,
        .global_settings = global_file,
    };
    var fake: FakeCatalog = .{ .gpa = gpa };
    defer fake.deinit();

    const net_rt: net_helper.Runtime = .{
        .db = project_db,
        .gpa = gpa,
        .owner = "sup:s_one",
        .clock = clk.clock(),
        .io = io,
        .workspace = root,
        .coordinator = &coord,
    };

    const lock_two = "worker: net_nr_two is locked by its session settings (cross_read); " ++
        "another session cannot read it";
    const lock_wtwo = "worker: net_nr_wtwo is locked by its session settings (cross_read); " ++
        "another session cannot read it";

    const list_res = try run_script(arena, &fake, net_rt,
        \\local l = net{list = true}
        \\assert(l.count == 2, "got " .. tostring(l.count) .. ": " .. l.text)
        \\assert(l.truncated == false, "unexpected truncation")
        \\assert(not l.text:find("nr_two", 1, true), "leaked nr_two: " .. l.text)
        \\assert(not l.text:find("nr_wtwo", 1, true), "leaked nr_wtwo: " .. l.text)
        \\assert(l.text:find("nr_one", 1, true), "missing nr_one: " .. l.text)
        \\assert(l.text:find("nr_three", 1, true), "missing nr_three: " .. l.text)
        \\return l.text
    );
    try testing.expect(!list_res.failed);

    // Locked session runs are refused across status, edit, pause, resume, stop, step, and drive.
    const locked_ops = [_][]const u8{
        "return net{status = \"nr_two\"}",
        try std.fmt.allocPrint(
            arena,
            "return net{{edit = \"nr_two\", base = \"{s}\", text = [===[{s}]===]}}",
            .{ digest_two, NET_ASK_USER },
        ),
        "return net{pause = \"nr_two\"}",
        "return net{resume = \"nr_two\"}",
        "return net{stop = \"nr_two\"}",
        "return net{step = \"nr_two\"}",
        "return net{drive = \"nr_two\"}",
    };
    for (locked_ops) |script| {
        const r = try run_script(arena, &fake, net_rt, script);
        try testing.expect(r.failed);
        try testing.expect(std.mem.find(u8, r.text, lock_two) != null);
        try testing.expect(std.mem.find(u8, r.text, "secret-question") == null);
    }

    const w_status = try run_script(arena, &fake, net_rt, "return net{status = \"nr_wtwo\"}");
    try testing.expect(w_status.failed);
    try testing.expect(std.mem.find(u8, w_status.text, lock_wtwo) != null);

    // Open peer session and own session runs still read; unknown run keeps its refusal text.
    const open_status = try run_script(arena, &fake, net_rt,
        \\local s = net{status = "nr_three"}
        \\assert(s.run == "nr_three", s.text)
        \\return s.text
    );
    try testing.expect(!open_status.failed);

    const own_status = try run_script(arena, &fake, net_rt,
        \\local s = net{status = "nr_one"}
        \\assert(s.run == "nr_one", s.text)
        \\return s.text
    );
    try testing.expect(!own_status.failed);

    const missing = try run_script(arena, &fake, net_rt, "return net{status = \"nr_none\"}");
    try testing.expect(missing.failed);
    try testing.expect(std.mem.find(u8, missing.text, "net: unknown run \"nr_none\"") != null);

    // Unlocking s_two makes nr_two and nr_wtwo visible in list and readable by status.
    try tmp.dir.deleteFile(io, "repo/.ymir/local/sessions/s_two/settings.json");
    const after_unlock = try run_script(arena, &fake, net_rt,
        \\local l = net{list = true}
        \\assert(l.count == 4, "expected 4 runs after unlock, got " .. tostring(l.count))
        \\local s = net{status = "nr_two"}
        \\assert(s.run == "nr_two", s.text)
        \\return s.text
    );
    try testing.expect(!after_unlock.failed);
}
