const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Coordination = @import("coordination.zig");
const clock_module = @import("../clock.zig");
const codemode = @import("../codemode/codemode.zig");
const catalog_module = @import("../codemode/catalog.zig");
const helpers = @import("../codemode/helpers.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const backlog = @import("../subagent/backlog.zig");
const commitments = @import("../subagent/commitments.zig");
const git_exec = @import("../subagent/git_exec.zig");
const run_module = @import("../subagent/run.zig");
const Runner = @import("runner.zig");
const FakeAgent = @import("agent.zig").FakeAgent;

const Empty = struct {
    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &.{};
    }
    fn start(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        return error.UnknownTool;
    }
    fn wait(
        _: *anyopaque,
        _: catalog_module.CallId,
        _: Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        unreachable;
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    clock: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 },
    coord: Coordination = undefined,
    arena_state: std.heap.ArenaAllocator,
    empty: u8 = 0,
    cat: catalog_module.Catalog = undefined,
    stop: std.atomic.Value(bool) = .init(false),
    project_buf: [256]u8 = undefined,
    planner_buf: [256]u8 = undefined,
    session_buf: [256]u8 = undefined,

    fn open(self: *Fixture, role: run_module.Role, seed_session: bool) !void {
        return self.open_with_root(role, seed_session, "");
    }

    fn open_with_root(
        self: *Fixture,
        role: run_module.Role,
        seed_session: bool,
        root: []const u8,
    ) !void {
        const gpa = testing.allocator;
        self.* = .{
            .tmp = testing.tmpDir(.{}),
            .arena_state = .init(gpa),
        };
        errdefer self.tmp.cleanup();
        errdefer self.arena_state.deinit();

        const project_db = try std.mem.printSentinel(
            &self.project_buf,
            ".zig-cache/tmp/{s}/project.db",
            .{&self.tmp.sub_path},
            0,
        );
        const planner_db = try std.mem.printSentinel(
            &self.planner_buf,
            ".zig-cache/tmp/{s}/planner.db",
            .{&self.tmp.sub_path},
            0,
        );
        const session_db_path = try std.mem.printSentinel(
            &self.session_buf,
            ".zig-cache/tmp/{s}/session.db",
            .{&self.tmp.sub_path},
            0,
        );

        if (seed_session) {
            var refusal: store.Refusal = .{};
            var sdb = try store.open(.session, session_db_path, .read_write, &refusal);
            defer sdb.close();
            try store.ensure(sdb, schema.in_place.agent_message, &refusal);
            try sdb.exec(
                \\INSERT INTO agent_message (n, at, data) VALUES
                \\ (1, 10, '{"role":"user","content":"please drop this commitment"}'),
                \\ (2, 20, '{"role":"assistant","content":"ok dropping it"}');
                \\INSERT INTO item (id, seq, kind, data) VALUES
                \\ ('msg_user1', 1, 'user_message', '{"text":"please drop this commitment"}'),
                \\ ('msg_asst2', 2, 'agent_message', '{"text":"ok dropping it"}');
            );
        }

        try self.coord.open(gpa, testing.io, self.clock.clock(), .{
            .project_db = project_db,
            .planner_db = planner_db,
            .session_db = if (seed_session) session_db_path else "",
            .root = root,
            .caller = .{
                .id = switch (role) {
                    .main => "s_main",
                    .orchestrator => "yw_orch",
                    else => "yw_subagent",
                },
                .session = "s_main",
                .cwd = if (root.len > 0) root else "/proj",
                .role = role,
            },
        });
        errdefer self.coord.deinit();
        const empty_tools: catalog_module.Catalog = .{
            .context = &self.empty,
            .vtable = &.{ .list = Empty.list, .start = Empty.start, .wait = Empty.wait },
        };
        self.cat = try self.coord.catalog(empty_tools);
    }

    fn deinit(self: *Fixture) void {
        self.coord.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn run(self: *Fixture, source: []const u8) ![]const u8 {
        const opts: codemode.Options = .{
            .stop = &self.stop,
            .coordination = self.coord.helpers(),
        };
        const res = try codemode.run(
            testing.allocator,
            self.arena_state.allocator(),
            self.cat,
            source,
            opts,
        );
        return res.text;
    }
};

test "commitment verb: SPECS usage and returns texts are pinned" {
    const spec = helpers.SPECS.get(.commitment);
    try testing.expectEqualStrings(
        "commitment{add=TEXT, kind=KIND, source={...}, parts?, run?} or " ++
            "commitment{id=N, part?, state=STATE, ...} or commitment{check=true} or " ++
            "commitment{file=PATH | {{text=, kind=, source=}, ...}}",
        spec.usage,
    );
    try testing.expectEqualStrings(
        "{id?, kind?, source?, state?, parts?, text, ids?, existing_ids?, " ++
            "added?, skipped?, file?, ok?, unowned_open?, merged_unverified?, " ++
            "merged_unverified_parts?, open_requests?}",
        spec.returns,
    );
}

test "commitment verb: create, own, in_lane, merged, verified, dropped and open in main role" {
    var f: Fixture = undefined;
    try f.open(.main, true);
    defer f.deinit();

    const out = try f.run(
        \\local c1 = commitment{
        \\  add = 'Fix scroll overlap',
        \\  kind = 'fix',
        \\  source = {decision = 'docs/x.md'},
        \\}
        \\assert(c1.id == 1)
        \\assert(c1.kind == 'fix')
        \\assert(c1.state == 'open')
        \\assert(c1.source.decision == 'docs/x.md')
        \\local exp1 = 'commitment #1 added (fix, open, source decision docs/x.md): '
        \\  .. 'Fix scroll overlap'
        \\assert(c1.text == exp1, c1.text)
        \\
        \\local c2 = commitment{
        \\  add = 'Handle request 12',
        \\  kind = 'feature',
        \\  source = {user_message = 12},
        \\  run = 'yw_owner1',
        \\}
        \\assert(c2.id == 2)
        \\assert(c2.state == 'owned')
        \\assert(c2.run == 'yw_owner1')
        \\assert(c2.source.user_message == 12)
        \\local exp2 = 'commitment #2 added (feature, owned, source user_message #12): '
        \\  .. 'Handle request 12'
        \\assert(c2.text == exp2, c2.text)
        \\
        \\local c3 = commitment{add='Mandate work', kind='bench', source={mandate='mail_7'}}
        \\assert(c3.source.mandate == 'mail_7')
        \\local c4 = commitment{add='Review note', kind='tuning', source={review='yw_rev1'}}
        \\assert(c4.source.review == 'yw_rev1')
        \\local c5 = commitment{add='Blocked lane', kind='cleanup', source={blocked_lane='yw_blk1'}}
        \\assert(c5.source.blocked_lane == 'yw_blk1')
        \\
        \\-- own -> in_lane -> merged (no gate) -> merged (with gate) -> verified
        \\local s_own = commitment{id=1, state='owned', run='yw_a'}
        \\assert(s_own.state == 'owned' and s_own.run == 'yw_a')
        \\
        \\local s_lane = commitment{id=1, state='in_lane', run='yw_a', branch='ymir/yw_a'}
        \\assert(s_lane.state == 'in_lane' and s_lane.run == 'yw_a')
        \\assert(s_lane.branch == 'ymir/yw_a')
        \\
        \\local s_m1 = commitment{id=1, state='merged', commit='abc1234'}
        \\assert(s_m1.state == 'merged' and s_m1.commit == 'abc1234' and s_m1.gate == '')
        \\assert(s_m1.run == nil and s_m1.branch == nil)
        \\
        \\local s_m2 = commitment{id=1, state='merged', commit='abc1234', gate='gate26'}
        \\assert(s_m2.state == 'merged' and s_m2.gate == 'gate26')
        \\
        \\local s_ver = commitment{
        \\  id=1, state='verified', commit='abc1234', test='zig build test -Dfilter=scroll',
        \\}
        \\assert(s_ver.state == 'verified' and s_ver.commit == 'abc1234')
        \\assert(s_ver.test == 'zig build test -Dfilter=scroll')
        \\
        \\-- owned -> open clears owner
        \\local s_open = commitment{id=2, state='open'}
        \\assert(s_open.state == 'open' and s_open.run == nil)
        \\
        \\-- dropped with verified user message
        \\local s_drop = commitment{id=3, state='dropped', reason='user dropped in msg_user1'}
        \\assert(s_drop.state == 'dropped' and s_drop.by_user == true)
        \\assert(s_drop.reason == 'user dropped in msg_user1')
        \\
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: unknown kind, state, part and source keys are refused with valid values" {
    var f: Fixture = undefined;
    try f.open(.main, false);
    defer f.deinit();

    const out = try f.run(
        \\local function err_of(args)
        \\  local ok, msg = pcall(commitment, args)
        \\  assert(not ok, 'expected failure')
        \\  return msg
        \\end
        \\local e_kind = err_of{add='x', kind='bogus', source={decision='d.md'}}
        \\local exp_kind = 'commitment: invalid kind "bogus" '
        \\  .. '(use feature, fix, bench, tuning, text or cleanup)'
        \\assert(e_kind == exp_kind, e_kind)
        \\
        \\local e_src = err_of{add='x', kind='fix', source={unknown='v'}}
        \\local exp_src = 'commitment: invalid source "unknown" '
        \\  .. '(use decision, user_message, mandate, review or blocked_lane)'
        \\assert(e_src == exp_src, e_src)
        \\
        \\local e_src_empty = err_of{add='x', kind='fix', source={}}
        \\local exp_empty = 'commitment: source must be a table with one key '
        \\  .. '(use decision, user_message, mandate, review or blocked_lane)'
        \\assert(e_src_empty == exp_empty, e_src_empty)
        \\
        \\local e_src_two = err_of{add='x', kind='fix', source={decision='a', mandate='b'}}
        \\local exp_two = 'commitment: source takes exactly one key '
        \\  .. '(use decision, user_message, mandate, review or blocked_lane)'
        \\assert(e_src_two == exp_two, e_src_two)
        \\
        \\local e_parts = err_of{
        \\  add='x', kind='fix', source={decision='d.md'}, parts={'code', 'bogus'},
        \\}
        \\assert(e_parts == 'commitment: invalid part "bogus" (use code, wiring or bench)', e_parts)
        \\
        \\local c = commitment{add='real', kind='fix', source={decision='d.md'}, parts={'code'}}
        \\local e_state = err_of{id=c.id, state='bogus'}
        \\local exp_state = 'commitment: invalid state "bogus" '
        \\  .. '(use open, owned, in_lane, merged, verified or dropped)'
        \\assert(e_state == exp_state, e_state)
        \\
        \\local e_part = err_of{id=c.id, part='bogus', state='open'}
        \\assert(e_part == 'commitment: invalid part "bogus" (use code, wiring or bench)', e_part)
        \\
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: missing union fields are refused" {
    var f: Fixture = undefined;
    try f.open(.main, false);
    defer f.deinit();

    const out = try f.run(
        \\local c = commitment{add='x', kind='fix', source={decision='d.md'}}
        \\local function err_of(args)
        \\  local ok, msg = pcall(commitment, args)
        \\  assert(not ok, 'expected failure')
        \\  return msg
        \\end
        \\assert(err_of{id=c.id, state='owned'} == 'commitment: owned requires run')
        \\local e_ir = err_of{id=c.id, state='in_lane', branch='ymir/a'}
        \\assert(e_ir == 'commitment: in_lane requires run', e_ir)
        \\local e_ib = err_of{id=c.id, state='in_lane', run='yw_1'}
        \\assert(e_ib == 'commitment: in_lane requires branch', e_ib)
        \\assert(err_of{id=c.id, state='merged'} == 'commitment: merged requires commit')
        \\local e_vc = err_of{id=c.id, state='verified', test='t'}
        \\assert(e_vc == 'commitment: verified requires commit', e_vc)
        \\local e_vt = err_of{id=c.id, state='verified', commit='abc'}
        \\assert(e_vt == 'commitment: verified requires test', e_vt)
        \\assert(err_of{id=c.id, state='dropped'} == 'commitment: dropped requires reason')
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: verified refused while a part is open and accepted when all parts verified" {
    var f: Fixture = undefined;
    try f.open(.main, false);
    defer f.deinit();

    const out = try f.run(
        \\local ok_dup, msg_dup = pcall(commitment, {
        \\  add='dup', kind='feature', source={decision='d.md'}, parts={'code', 'code'},
        \\})
        \\assert(not ok_dup and msg_dup == 'commitment: duplicate part "code"', tostring(msg_dup))
        \\
        \\local c = commitment{
        \\  add='Add metric',
        \\  kind='feature',
        \\  source={decision='docs/m.md'},
        \\  parts={'code', 'wiring'},
        \\}
        \\assert(#c.parts == 2)
        \\assert(c.parts[1].kind == 'code' and c.parts[1].state == 'open')
        \\assert(c.parts[2].kind == 'wiring' and c.parts[2].state == 'open')
        \\local exp_c = 'commitment #1 added (feature, open, source decision docs/m.md) '
        \\  .. '[parts: code=open, wiring=open]: Add metric'
        \\assert(c.text == exp_c, c.text)
        \\
        \\local ok_missing, msg_missing = pcall(commitment, {
        \\  id=c.id, part='bench', state='owned', run='yw_1',
        \\})
        \\assert(not ok_missing)
        \\assert(msg_missing == 'commitment: #1 has no part "bench"', tostring(msg_missing))
        \\
        \\-- Move wiring to merged, leave code open -> verified must be refused naming both parts.
        \\local p_w = commitment{id=c.id, part='wiring', state='merged', commit='sha1'}
        \\assert(p_w.parts[2].state == 'merged' and p_w.parts[2].commit == 'sha1')
        \\
        \\local ok_ver1, msg_ver1 = pcall(commitment, {
        \\  id=c.id, state='verified', commit='sha2', test='zig build test',
        \\})
        \\assert(not ok_ver1)
        \\local exp_v1 = 'commitment: #1 cannot be verified while parts are not verified: '
        \\  .. 'code (open), wiring (merged)'
        \\assert(msg_ver1 == exp_v1, msg_ver1)
        \\
        \\-- Verify code only -> still refused naming wiring.
        \\commitment{id=c.id, part='code', state='verified', commit='sha1', test='code test'}
        \\local ok_ver2, msg_ver2 = pcall(commitment, {
        \\  id=c.id, state='verified', commit='sha2', test='zig build test',
        \\})
        \\assert(not ok_ver2)
        \\local exp_v2 = 'commitment: #1 cannot be verified while parts are not verified: '
        \\  .. 'wiring (merged)'
        \\assert(msg_ver2 == exp_v2, msg_ver2)
        \\
        \\-- Verify wiring -> commitment verified now succeeds.
        \\commitment{id=c.id, part='wiring', state='verified', commit='sha2', test='wiring test'}
        \\local ver = commitment{id=c.id, state='verified', commit='sha2', test='all tests'}
        \\assert(ver.state == 'verified')
        \\local exp_ver = 'commitment #1 verified (feature, verified, source decision docs/m.md) '
        \\  .. '[parts: code=verified, wiring=verified]: Add metric'
        \\assert(ver.text == exp_ver, ver.text)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: model drop without verified user message is refused" {
    var f: Fixture = undefined;
    try f.open(.main, true);
    defer f.deinit();

    const out = try f.run(
        \\local c = commitment{
        \\  add='Keep this', kind='text', source={decision='d.md'}, parts={'code'},
        \\}
        \\local expected = 'commitment: #1: dropping requires a reason quoting a user message id'
        \\local function check_refused(reason)
        \\  local ok, msg = pcall(commitment, {id=c.id, state='dropped', reason=reason})
        \\  assert(not ok, 'expected drop refusal for: ' .. reason)
        \\  assert(msg == expected, msg)
        \\end
        \\check_refused('no longer needed')
        \\check_refused('user dropped in msg_999')
        \\check_refused('user dropped in #999')
        \\check_refused('assistant said so in msg_asst2')
        \\check_refused('assistant said so in n=2')
        \\
        \\-- Part drop also requires a verified user message id.
        \\local ok_p, msg_p = pcall(commitment, {
        \\  id=c.id, part='code', state='dropped', reason='fake msg_999',
        \\})
        \\local exp_p = 'commitment: #1 part code: '
        \\  .. 'dropping requires a reason quoting a user message id'
        \\assert(not ok_p and msg_p == exp_p, tostring(msg_p))
        \\
        \\-- Real user message ids are accepted and set by_user = true.
        \\local dp = commitment{id=c.id, part='code', state='dropped', reason='user dropped in n=1'}
        \\assert(dp.parts[1].state == 'dropped' and dp.parts[1].by_user == true)
        \\local dc = commitment{id=c.id, state='dropped', reason='user dropped in msg_user1'}
        \\assert(dc.state == 'dropped' and dc.by_user == true)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: check lists unowned open and merged-not-verified commitments and parts" {
    var f: Fixture = undefined;
    try f.open(.main, false);
    defer f.deinit();

    const out = try f.run(
        \\-- Clean empty project.
        \\local empty = commitment{check=true}
        \\assert(empty.ok == true)
        \\assert(#empty.unowned_open == 0)
        \\assert(#empty.merged_unverified == 0)
        \\assert(#empty.merged_unverified_parts == 0)
        \\local exp_ok = 'commitments check: ok (0 unowned open, 0 merged not verified)'
        \\assert(empty.text == exp_ok, empty.text)
        \\
        \\-- #1: unowned open
        \\commitment{add='Unowned open item', kind='fix', source={decision='docs/a.md'}}
        \\-- #2: owned (should NOT be listed)
        \\commitment{add='Owned item', kind='feature', source={decision='docs/b.md'}, run='yw_own'}
        \\-- #3: merged commitment (should be listed in merged_unverified)
        \\local c3 = commitment{add='Merged item', kind='bench', source={mandate='m1'}, run='yw_b'}
        \\commitment{id=c3.id, state='merged', commit='deadbeef'}
        \\-- #4: owned commitment with one merged part and one verified part
        \\local c4 = commitment{
        \\  add='Parted item', kind='feature', source={review='yw_r1'},
        \\  parts={'code', 'wiring'}, run='yw_p',
        \\}
        \\commitment{id=c4.id, part='code', state='verified', commit='aaa111', test='ok'}
        \\commitment{id=c4.id, part='wiring', state='merged', commit='bbb222', gate='gate26'}
        \\
        \\local r = commitment{check=true}
        \\assert(r.ok == false)
        \\assert(#r.unowned_open == 1 and r.unowned_open[1].id == 1)
        \\assert(#r.merged_unverified == 1 and r.merged_unverified[1].id == 3)
        \\assert(#r.merged_unverified_parts == 1)
        \\assert(r.merged_unverified_parts[1].commitment == 4)
        \\assert(r.merged_unverified_parts[1].part == 'wiring')
        \\assert(r.merged_unverified_parts[1].commit == 'bbb222')
        \\assert(r.merged_unverified_parts[1].gate == 'gate26')
        \\local hdr = 'commitments check: 1 unowned open, 2 merged not verified'
        \\assert(r.text:find(hdr, 1, true) == 1, r.text)
        \\assert(r.text:find('open (unowned) commitment #1', 1, true) ~= nil, r.text)
        \\assert(r.text:find('merged (unverified) commitment #3', 1, true) ~= nil, r.text)
        \\local mp_line = 'merged (unverified) commitment #4 part wiring'
        \\assert(r.text:find(mp_line, 1, true) ~= nil, r.text)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: file adds N commitments atomically and adds none on one bad entry" {
    var f: Fixture = undefined;
    try f.open(.main, false);
    defer f.deinit();

    const out = try f.run(
        \\local ok_empty, msg_empty = pcall(commitment, {file={}})
        \\assert(not ok_empty)
        \\assert(msg_empty == 'commitment: file must be a non-empty list', tostring(msg_empty))
        \\
        \\-- Batch with one bad entry must fail and add ZERO commitments.
        \\local ok_bad, msg_bad = pcall(commitment, {
        \\  file = {
        \\    {text='Good note', kind='fix', source={review='yw_rev1'}},
        \\    {text='Bad kind', kind='nope', source={blocked_lane='yw_blk1'}},
        \\  },
        \\})
        \\assert(not ok_bad)
        \\local exp_bad = 'commitment: file[2]: invalid kind "nope" '
        \\  .. '(use feature, fix, bench, tuning, text or cleanup)'
        \\assert(msg_bad == exp_bad, msg_bad)
        \\local chk0 = commitment{check=true}
        \\assert(chk0.ok == true and #chk0.unowned_open == 0)
        \\
        \\-- Valid batch adds all entries in one call and returns ids.
        \\local filed = commitment{
        \\  file = {
        \\    {text='Review note 1', kind='fix', source={review='yw_rev1'}},
        \\    {text='Blocked lane 2', kind='cleanup', source={blocked_lane='yw_blk2'}},
        \\    {text='Decision 3', kind='tuning', source={decision='docs/t.md'}, parts={'bench'}},
        \\  },
        \\}
        \\assert(#filed.ids == 3 and filed.ids[1] == 1 and filed.ids[2] == 2 and filed.ids[3] == 3)
        \\local l1 = 'commitment #1 added (fix, open, source review yw_rev1): Review note 1'
        \\local l2 = 'commitment #2 added (cleanup, open, source blocked_lane yw_blk2): '
        \\  .. 'Blocked lane 2'
        \\local l3 = 'commitment #3 added (tuning, open, source decision docs/t.md) '
        \\  .. '[parts: bench=open]: Decision 3'
        \\assert(filed.text:find(l1, 1, true) ~= nil, filed.text)
        \\assert(filed.text:find(l2, 1, true) ~= nil, filed.text)
        \\assert(filed.text:find(l3, 1, true) ~= nil, filed.text)
        \\local chk1 = commitment{check=true}
        \\assert(chk1.ok == false and #chk1.unowned_open == 3)
        \\
        \\-- Batch over FILE_MAX (200) is refused without adding rows.
        \\local big = {}
        \\for i = 1, 201 do
        \\  big[i] = {text='item ' .. i, kind='cleanup', source={review='yw_r'}}
        \\end
        \\local ok_big, msg_big = pcall(commitment, {file=big})
        \\assert(not ok_big)
        \\assert(msg_big == 'commitment: file takes at most 200 entries', tostring(msg_big))
        \\local chk2 = commitment{check=true}
        \\assert(chk2.ok == false and #chk2.unowned_open == 3)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: query from commitments and commitment_parts returns rows" {
    var f: Fixture = undefined;
    try f.open(.main, false);
    defer f.deinit();

    const out = try f.run(
        \\-- Query before table exists returns 0 rows cleanly.
        \\local q0 = query{from='commitments'}
        \\assert(q0.count == 0)
        \\local qp0 = query{from='commitment_parts'}
        \\assert(qp0.count == 0)
        \\
        \\local c1 = commitment{
        \\  add='First', kind='fix', source={decision='docs/1.md'}, parts={'code', 'wiring'},
        \\}
        \\commitment{id=c1.id, state='in_lane', run='yw_1', branch='ymir/yw_1'}
        \\commitment{id=c1.id, part='code', state='merged', commit='sha_code'}
        \\
        \\local q1 = query{
        \\  from='commitments',
        \\  where={kind='fix', state_tag='in_lane'},
        \\  select={
        \\    'id', 'kind', 'source_tag', 'source_text', 'state_tag', 'run', 'branch', 'text',
        \\  },
        \\}
        \\assert(q1.count == 1)
        \\assert(q1.rows[1].id == 1)
        \\assert(q1.rows[1].kind == 'fix')
        \\assert(q1.rows[1].source_tag == 'decision')
        \\assert(q1.rows[1].source_text == 'docs/1.md')
        \\assert(q1.rows[1].state_tag == 'in_lane')
        \\assert(q1.rows[1].run == 'yw_1')
        \\assert(q1.rows[1].branch == 'ymir/yw_1')
        \\
        \\local qp1 = query{
        \\  from='commitment_parts',
        \\  where={kind='code', state_tag='merged'},
        \\  select={'commitment', 'kind', 'state_tag', 'commit'},
        \\}
        \\assert(qp1.count == 1)
        \\assert(qp1.rows[1].commitment == 1)
        \\assert(qp1.rows[1].kind == 'code')
        \\assert(qp1.rows[1].state_tag == 'merged')
        \\assert(qp1.rows[1].commit == 'sha_code')
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: subagent role may add, file and check, but state changes are refused" {
    var fw: Fixture = undefined;
    try fw.open(.subagent, false);
    defer fw.deinit();

    const w_out = try fw.run(
        \\local c = commitment{add='Subagent filed', kind='fix', source={review='yw_rev'}}
        \\assert(c.id == 1)
        \\local filed = commitment{
        \\  file={{text='Batch item', kind='cleanup', source={blocked_lane='yw_b'}}},
        \\}
        \\assert(#filed.ids == 1 and filed.ids[1] == 2)
        \\local chk = commitment{check=true}
        \\assert(chk.ok == false and #chk.unowned_open == 2)
        \\
        \\local ok, msg = pcall(commitment, {id=1, state='owned', run='yw_subagent'})
        \\assert(not ok, 'subagent state change must be refused')
        \\local exp = 'commitment: only main and orchestrator sessions may change '
        \\  .. 'commitment state; ask your orchestrator (msg) if you need one moved'
        \\assert(msg == exp, msg)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", w_out);

    // Orchestrator (orchestrator) role IS allowed to change state.
    var fo: Fixture = undefined;
    try fo.open(.orchestrator, false);
    defer fo.deinit();

    const o_out = try fo.run(
        \\local c = commitment{add='Orch item', kind='feature', source={mandate='m_9'}}
        \\local s = commitment{id=c.id, state='owned', run='yw_orch'}
        \\assert(s.state == 'owned' and s.run == 'yw_orch')
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", o_out);
}

test "commitment verb: subagent add with run and file with run or state are refused" {
    var fw: Fixture = undefined;
    try fw.open(.subagent, false);
    defer fw.deinit();

    const w_out = try fw.run(
        \\local ok_add, msg_add = pcall(commitment, {
        \\  add='Try own', kind='fix', source={review='yw_r'}, run='yw_subagent',
        \\})
        \\assert(not ok_add, 'subagent add with run must be refused')
        \\local exp_add = 'commitment: only main and orchestrator sessions may set run on add; '
        \\  .. 'ask your orchestrator (msg) if you need one owned'
        \\assert(msg_add == exp_add, tostring(msg_add))
        \\assert(query{from='commitments'}.count == 0)
        \\
        \\local ok_fr, msg_fr = pcall(commitment, {
        \\  file = {
        \\    {text='Good', kind='fix', source={review='yw_r'}},
        \\    {text='Owned', kind='fix', source={review='yw_r'}, run='yw_subagent'},
        \\  },
        \\})
        \\assert(not ok_fr, 'subagent file with run must be refused')
        \\assert(msg_fr == 'commitment: file[2]: unknown field "run"', tostring(msg_fr))
        \\assert(query{from='commitments'}.count == 0)
        \\
        \\local ok_fs, msg_fs = pcall(commitment, {
        \\  file = {
        \\    {text='With state', kind='fix', source={review='yw_r'}, state='owned'},
        \\  },
        \\})
        \\assert(not ok_fs, 'file with state must be refused')
        \\assert(msg_fs == 'commitment: file[1]: unknown field "state"', tostring(msg_fs))
        \\assert(query{from='commitments'}.count == 0)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", w_out);

    var fm: Fixture = undefined;
    try fm.open(.main, false);
    defer fm.deinit();

    const m_out = try fm.run(
        \\local ok_mr, msg_mr = pcall(commitment, {
        \\  file = {
        \\    {text='Main file run', kind='fix', source={review='yw_r'}, run='yw_main'},
        \\  },
        \\})
        \\assert(not ok_mr, 'main file with run must be refused')
        \\assert(msg_mr == 'commitment: file[1]: unknown field "run"', tostring(msg_mr))
        \\
        \\local c = commitment{
        \\  add='Main owned', kind='feature', source={decision='d.md'}, run='yw_main',
        \\}
        \\assert(c.state == 'owned' and c.run == 'yw_main')
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", m_out);
}

test "commitment verb: drop cascades to parts, blocks part edits, and part demotes verified" {
    var f: Fixture = undefined;
    try f.open(.main, true);
    defer f.deinit();

    const out = try f.run(
        \\local c1 = commitment{
        \\  add='Drop me', kind='feature', source={decision='d.md'}, parts={'code', 'wiring'},
        \\}
        \\commitment{id=c1.id, part='code', state='merged', commit='sha_c'}
        \\
        \\-- Verified gate still refuses while a part is open.
        \\local ok_v, msg_v = pcall(commitment, {
        \\  id=c1.id, state='verified', commit='sha_c', test='zig build test',
        \\})
        \\assert(not ok_v)
        \\local exp_v = 'commitment: #1 cannot be verified while parts are not verified: '
        \\  .. 'code (merged), wiring (open)'
        \\assert(msg_v == exp_v, tostring(msg_v))
        \\
        \\-- Drop cascades to all non-dropped parts and check stays ok.
        \\local d = commitment{id=c1.id, state='dropped', reason='user dropped in msg_user1'}
        \\assert(d.state == 'dropped' and d.by_user == true)
        \\assert(d.parts[1].state == 'dropped' and d.parts[1].by_user == true)
        \\assert(d.parts[1].reason == 'user dropped in msg_user1')
        \\assert(d.parts[2].state == 'dropped' and d.parts[2].by_user == true)
        \\assert(d.parts[2].reason == 'user dropped in msg_user1')
        \\local chk1 = commitment{check=true}
        \\assert(chk1.ok == true and #chk1.merged_unverified_parts == 0)
        \\
        \\-- Any part change on a dropped commitment is refused.
        \\local ok_dp, msg_dp = pcall(commitment, {id=c1.id, part='code', state='open'})
        \\assert(not ok_dp)
        \\assert(msg_dp == 'commitment: #1 is dropped; its parts do not change', tostring(msg_dp))
        \\
        \\-- Part leaving verified demotes a verified parent to merged and check lists it.
        \\local c2 = commitment{
        \\  add='Demote me', kind='fix', source={decision='d2.md'}, parts={'code', 'wiring'},
        \\}
        \\commitment{id=c2.id, part='code', state='verified', commit='sha_c', test='t1'}
        \\commitment{id=c2.id, part='wiring', state='verified', commit='sha_w', test='t2'}
        \\local v2 = commitment{id=c2.id, state='verified', commit='sha_all', test='all'}
        \\assert(v2.state == 'verified')
        \\assert(commitment{check=true}.ok == true)
        \\
        \\local dem = commitment{id=c2.id, part='code', state='open'}
        \\assert(dem.state == 'merged' and dem.commit == 'sha_all')
        \\assert(dem.gate == nil or dem.gate == '')
        \\assert(dem.parts[1].state == 'open' and dem.parts[2].state == 'verified')
        \\local chk2 = commitment{check=true}
        \\assert(chk2.ok == false and #chk2.merged_unverified == 1)
        \\assert(chk2.merged_unverified[1].id == c2.id)
        \\assert(chk2.merged_unverified[1].commit == 'sha_all')
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: merged, verified or dropped commitment closes its linked request row" {
    var f: Fixture = undefined;
    try f.open(.main, true);
    defer f.deinit();

    const out = try f.run(
        \\local function req(id)
        \\  local q = query{from='requests', where={id=id}, select={'id', 'state', 'done_ref'}}
        \\  return q.rows[1]
        \\end
        \\local r1 = request{text='Fix the scroll'}
        \\local c1 = commitment{
        \\  add='Fix scroll', kind='fix', source={user_message=r1.id}, run='yw_a',
        \\}
        \\local m = commitment{id=c1.id, state='merged', commit='sha1'}
        \\local exp_m = 'commitment #1 merged (fix, merged, source user_message #1): Fix scroll'
        \\  .. '\nrequest #1 done'
        \\assert(m.text == exp_m, m.text)
        \\assert(req(r1.id).state == 'done' and req(r1.id).done_ref == 'sha1')
        \\
        \\local r2 = request{text='Drop the banner'}
        \\local c2 = commitment{add='Drop banner', kind='text', source={user_message=r2.id}}
        \\local d = commitment{id=c2.id, state='dropped', reason='user dropped in msg_user1'}
        \\assert(d.state == 'dropped')
        \\assert(req(r2.id).state == 'dropped', req(r2.id).state)
        \\
        \\local r3 = request{text='Verify me'}
        \\local c3 = commitment{
        \\  add='Verify', kind='feature', source={user_message=r3.id}, run='yw_b',
        \\}
        \\commitment{id=c3.id, state='verified', commit='sha3', test='t3'}
        \\assert(req(r3.id).state == 'done' and req(r3.id).done_ref == 'sha3')
        \\
        \\-- Owned and in_lane do not close the request row.
        \\local r4 = request{text='Still working'}
        \\local c4 = commitment{add='Work', kind='fix', source={user_message=r4.id}}
        \\commitment{id=c4.id, state='in_lane', run='yw_c', branch='ymir/yw_c'}
        \\assert(req(r4.id).state == 'open', req(r4.id).state)
        \\
        \\-- A closed request row keeps its state.
        \\local r5 = request{text='Rejected one'}
        \\request{id=r5.id, state='rejected', decision='user rejected in msg_user1'}
        \\local c5 = commitment{add='Late', kind='fix', source={user_message=r5.id}, run='yw_d'}
        \\local m5 = commitment{id=c5.id, state='merged', commit='sha5'}
        \\assert(req(r5.id).state == 'rejected', req(r5.id).state)
        \\local exp_m5 = 'commitment #5 merged (fix, merged, source user_message #5): Late'
        \\assert(m5.text == exp_m5, m5.text)
        \\assert(commitment{check=true}.ok == false)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: check lists open request rows of merged, verified or dropped commitments" {
    var f: Fixture = undefined;
    try f.open(.main, false);
    defer f.deinit();

    const out = try f.run(
        \\local r1 = request{text='Close me'}
        \\local c1 = commitment{
        \\  add='Close', kind='fix', source={user_message=r1.id}, run='yw_a',
        \\}
        \\commitment{id=c1.id, state='verified', commit='sha1', test='t1'}
        \\local ok_chk = commitment{check=true}
        \\assert(ok_chk.ok == true and #ok_chk.open_requests == 0, ok_chk.text)
        \\local exp_ok = 'commitments check: ok (0 unowned open, 0 merged not verified)'
        \\assert(ok_chk.text == exp_ok, ok_chk.text)
        \\
        \\-- The request row opens again after the commitment closed: check lists it.
        \\request{id=r1.id, state='in_lane', run='yw_x'}
        \\local chk = commitment{check=true}
        \\assert(chk.ok == false)
        \\assert(#chk.open_requests == 1)
        \\assert(chk.open_requests[1].request == r1.id)
        \\assert(chk.open_requests[1].commitment == c1.id)
        \\assert(chk.open_requests[1].commitment_state == 'verified')
        \\assert(chk.open_requests[1].request_state == 'in_lane')
        \\local exp = 'commitments check: 0 unowned open, 0 merged not verified, '
        \\  .. '1 request open after its commitment closed'
        \\  .. '\nopen request #1 (in_lane) of verified commitment #1: Close me'
        \\assert(chk.text == exp, chk.text)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitment verb: a part change moves an open commitment only when parts allow" {
    var f: Fixture = undefined;
    try f.open(.main, false);
    defer f.deinit();

    const out = try f.run(
        \\local function add(text, parts)
        \\  return commitment{
        \\    add=text, kind='feature', source={decision='d.md'}, parts=parts,
        \\  }
        \\end
        \\local c1 = add('Owned by part', {'code', 'wiring'})
        \\local p1 = commitment{id=c1.id, part='code', state='owned', run='yw_a'}
        \\assert(p1.state == 'owned' and p1.run == 'yw_a', p1.text)
        \\
        \\local c2 = add('In lane by part', {'code', 'wiring'})
        \\local p2 = commitment{
        \\  id=c2.id, part='wiring', state='in_lane', run='yw_b', branch='ymir/b',
        \\}
        \\assert(p2.state == 'in_lane' and p2.run == 'yw_b' and p2.branch == 'ymir/b', p2.text)
        \\
        \\-- Single-part commitment merges when its only part merges.
        \\local c3 = add('Merged single part', {'code'})
        \\local p3 = commitment{id=c3.id, part='code', state='merged', commit='sha3', gate='g3'}
        \\assert(p3.state == 'merged' and p3.commit == 'sha3' and p3.gate == 'g3', p3.text)
        \\
        \\-- Two-part commitment stays open when only code merges and wiring is still open.
        \\local c4 = add('Parted stays open', {'code', 'wiring'})
        \\local p4a = commitment{id=c4.id, part='code', state='merged', commit='sha4a'}
        \\assert(p4a.state == 'open', p4a.text)
        \\local ok_m, msg_m = pcall(commitment, {id=c4.id, state='merged', commit='sha4a'})
        \\assert(not ok_m, 'merged must be refused while wiring is open')
        \\local exp_m = 'commitment: #4 cannot be merged while parts are open: wiring (open)'
        \\assert(msg_m == exp_m, tostring(msg_m))
        \\
        \\-- Once wiring also closes, the open parent promotes to merged.
        \\local p4b = commitment{
        \\  id=c4.id, part='wiring', state='verified', commit='sha4b', test='t',
        \\}
        \\assert(p4b.state == 'merged' and p4b.commit == 'sha4b', p4b.text)
        \\
        \\-- A part back to open does not change an owned commitment.
        \\local p5 = commitment{id=c1.id, part='code', state='open'}
        \\assert(p5.state == 'owned' and p5.run == 'yw_a', p5.text)
        \\
        \\local chk = commitment{check=true}
        \\assert(chk.ok == false and #chk.unowned_open == 0, chk.text)
        \\assert(#chk.merged_unverified == 2, chk.text)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out);
}

test "commitments S2: runner closes answered user request row and keeps failed or tracked ones" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var clock_state: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };
    var fake: FakeAgent = .init(gpa);
    defer fake.deinit();
    var discard: std.Io.Writer.Discarding = .init(&.{});
    var runner = try Runner.open(gpa, io, &discard.writer, .{
        .root = root,
        .session = "s_ans",
        .launch_folder = root,
        .settings_files = .{},
        .agent = fake.agent(),
        .clock = clock_state.clock(),
        .lock_wait_ms = 0,
        .state_root = root,
    });
    defer runner.close();

    // 1. User prompt answered cleanly -> said row closes as done with assistant message id.
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"turn/start\",\"params\":" ++
            "{\"session\":\"s_ans\",\"input\":{\"text\":\"Explain query syntax\"}}}",
    );
    var steps: usize = 0;
    while (runner.busy() and steps < 200) : (steps += 1) try runner.step();
    try testing.expect(!runner.busy());

    const planner_path = try arena.dupeSentinel(
        u8,
        try std.fs.path.join(arena, &.{ root, "planner.db" }),
        0,
    );
    var refusal: store.Refusal = .{};
    var pdb = try store.open(.planner, planner_path, .read_write, &refusal);
    defer pdb.close();

    const r1 = (try backlog.get(pdb, arena, runner.backlog_project(), 1)).?;
    try testing.expectEqual(backlog.State.done, r1.state);
    try testing.expect(r1.done_ref.len > 0);
    try testing.expect(std.mem.startsWith(u8, r1.done_ref, "a"));

    // 2. Interrupted turn must keep its said row open.
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"turn/start\",\"params\":" ++
            "{\"session\":\"s_ans\",\"input\":{\"text\":\"Interrupted request\"}}}",
    );
    try testing.expect(runner.busy());
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"turn/interrupt\",\"params\":" ++
            "{\"session\":\"s_ans\"}}",
    );
    try testing.expect(!runner.busy());
    const r2 = (try backlog.get(pdb, arena, runner.backlog_project(), 2)).?;
    try testing.expectEqual(backlog.State.open, r2.state);

    // 3. Said row linked to an open commitment stays open even after the turn completes.
    try runner.handle_line(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"turn/start\",\"params\":" ++
            "{\"session\":\"s_ans\",\"input\":{\"text\":\"Build feature tracked in commitment\"}}}",
    );
    const added = try commitments.add(runner.project_db, .{
        .text = "Build feature",
        .kind = .feature,
        .source = .{ .user_message = 3 },
        .run = "yw_feat",
    }, 100);
    try testing.expect(added == .ok);
    steps = 0;
    while (runner.busy() and steps < 200) : (steps += 1) try runner.step();
    try testing.expect(!runner.busy());
    const r3 = (try backlog.get(pdb, arena, runner.backlog_project(), 3)).?;
    try testing.expectEqual(backlog.State.open, r3.state);
}

test "commitments S2: lane merge, open-part guard, requests view and queries work together" {
    var f: Fixture = undefined;
    try f.open(.main, true);
    defer f.deinit();
    f.coord.backlog_project = "p1";
    f.coord.coordinator.backlog_project = "p1";
    const arena = f.arena_state.allocator();

    // Seed requests, backlog task, and commitments (plain lane, parted lane, answered request).
    const setup = try f.run(
        \\local r_ans = request{text='Answer directly'}
        \\local r_lane = request{text='Direct lane work'}
        \\request{id=r_lane.id, state='in_lane', run='yw_direct'}
        \\local r_part = request{text='Code and bench work'}
        \\request{id=r_part.id, state='in_lane', run='yw_code'}
        \\local r_rej = request{text='Rejected by user'}
        \\request{id=r_rej.id, state='rejected', decision='user rejected in msg_user1'}
        \\backlog{add='Internal task', kind='task'}
        \\
        \\local c_part = commitment{
        \\  add='Code and bench commitment', kind='feature',
        \\  source={user_message=r_part.id}, parts={'code', 'bench'},
        \\}
        \\commitment{
        \\  id=c_part.id, part='code', state='in_lane',
        \\  run='yw_code', branch='ymir/yw_code',
        \\}
        \\assert(r_ans.id == 1 and r_lane.id == 2 and r_part.id == 3 and r_rej.id == 4)
        \\assert(c_part.id == 1)
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", setup);

    // 1. Answer closes r_ans.
    const ans_res = try commitments.close_answered_request(
        f.coord.db,
        f.coord.planner_db,
        arena,
        "p1",
        1,
        "a_10",
        200,
    );
    try testing.expectEqual(
        commitments.RequestClose{ .closed = .{ .request = 1, .state = .done } },
        ans_res,
    );

    // 2. Direct lane merge closes r_lane.
    const m_direct = try commitments.on_lane_merge(
        f.coord.db,
        f.coord.planner_db,
        arena,
        "p1",
        "yw_direct",
        "sha_direct",
        210,
    );
    try testing.expectEqual(@as(usize, 1), m_direct.closed_requests.len);
    try testing.expectEqual(@as(i64, 2), m_direct.closed_requests[0]);

    // 3. Code lane merges while bench part is still open -> c_part and r_part MUST stay open.
    const m_code = try commitments.on_lane_merge(
        f.coord.db,
        f.coord.planner_db,
        arena,
        "p1",
        "yw_code",
        "sha_code",
        220,
    );
    try testing.expectEqual(@as(usize, 1), m_code.merged_parts.len);
    try testing.expectEqual(@as(usize, 0), m_code.merged_commitments.len);
    try testing.expectEqual(@as(usize, 1), m_code.kept_open_commitments.len);
    try testing.expectEqual(@as(usize, 0), m_code.closed_requests.len);
    try testing.expectEqual(@as(usize, 1), m_code.kept_open_requests.len);

    // Fold/requests view still shows r_part and omits closed r_ans, r_lane, r_rej.
    const block_mid = try backlog.block_lines(f.coord.planner_db, arena, "p1");
    try testing.expect(std.mem.find(u8, block_mid, "Code and bench work") != null);
    try testing.expect(std.mem.find(u8, block_mid, "Answer directly") == null);
    try testing.expect(std.mem.find(u8, block_mid, "Direct lane work") == null);

    // Verify queries: requests, backlog, commitments, commitment_parts all work cleanly together.
    const mid = try f.run(
        \\-- Default requests ordering puts open/in_lane rows ahead of done/rejected.
        \\local reqs_def = query{from='requests', select={'id', 'state'}}
        \\assert(reqs_def.count == 4, tostring(reqs_def.count))
        \\assert(reqs_def.rows[1].id == 3 and reqs_def.rows[1].state == 'in_lane')
        \\
        \\local reqs = query{
        \\  from='requests', select={'id', 'kind', 'state', 'done_ref'}, order='id',
        \\}
        \\assert(reqs.count == 4, tostring(reqs.count))
        \\assert(reqs.rows[1].id == 1 and reqs.rows[1].state == 'done')
        \\assert(reqs.rows[1].done_ref == 'a_10')
        \\assert(reqs.rows[2].id == 2 and reqs.rows[2].state == 'done')
        \\assert(reqs.rows[2].done_ref == 'sha_direct')
        \\assert(reqs.rows[3].id == 3 and reqs.rows[3].state == 'in_lane')
        \\assert(reqs.rows[4].id == 4 and reqs.rows[4].state == 'rejected')
        \\
        \\local bl = query{from='backlog', select={'id', 'kind', 'state'}, order='id'}
        \\assert(bl.count == 5, tostring(bl.count))
        \\assert(bl.rows[5].kind == 'task' and bl.rows[5].state == 'open')
        \\
        \\local cm = query{from='commitments', select={'id', 'state_tag'}}
        \\assert(cm.count == 1 and cm.rows[1].state_tag == 'open')
        \\
        \\local cp = query{
        \\  from='commitment_parts', select={'commitment', 'kind', 'state_tag'}, order='kind',
        \\}
        \\assert(cp.count == 2)
        \\assert(cp.rows[1].kind == 'bench' and cp.rows[1].state_tag == 'open')
        \\assert(cp.rows[2].kind == 'code' and cp.rows[2].state_tag == 'merged')
        \\
        \\-- Bench part starts in its own lane.
        \\commitment{
        \\  id=1, part='bench', state='in_lane', run='yw_bench', branch='ymir/yw_bench',
        \\}
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", mid);

    // 4. Bench lane merges -> all parts merged -> commitment merges and r_part closes as done.
    const m_bench = try commitments.on_lane_merge(
        f.coord.db,
        f.coord.planner_db,
        arena,
        "p1",
        "yw_bench",
        "sha_bench",
        230,
    );
    try testing.expectEqual(@as(usize, 1), m_bench.merged_parts.len);
    try testing.expectEqual(@as(usize, 1), m_bench.merged_commitments.len);
    try testing.expectEqual(@as(usize, 1), m_bench.closed_requests.len);
    try testing.expectEqual(@as(i64, 3), m_bench.closed_requests[0]);

    // Fold/requests view now omits all closed requests; only the open backlog task remains.
    const block_end = try backlog.block_lines(f.coord.planner_db, arena, "p1");
    try testing.expect(std.mem.find(u8, block_end, "Code and bench work") == null);
    try testing.expect(std.mem.find(u8, block_end, "1 more: query{from=\"backlog\"}") != null);

    // Verify final query states across requests, commitments, and backlog.
    const fin = try f.run(
        \\local r3 = query{from='requests', where={id=3}, select={'state', 'done_ref'}}.rows[1]
        \\assert(r3.state == 'done' and r3.done_ref == 'sha_bench')
        \\local c1 = query{from='commitments', where={id=1}, select={'state_tag', 'commit'}}.rows[1]
        \\assert(c1.state_tag == 'merged' and c1.commit == 'sha_bench')
        \\local bl_open = query{from='backlog', where={state='open'}, select={'kind'}}
        \\assert(bl_open.count == 1 and bl_open.rows[1].kind == 'task')
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", fin);
}

fn test_git_ok(arena: Allocator, repo: []const u8, args: []const []const u8) ![]const u8 {
    const out = (try git_exec.git(arena, testing.io, repo, args)) orelse return error.GitFailed;
    return std.mem.trim(u8, out, " \t\r\n");
}

fn test_git_commit(
    arena: Allocator,
    repo_dir: std.Io.Dir,
    repo_path: []const u8,
    file_name: []const u8,
    content: []const u8,
    msg: []const u8,
) ![]const u8 {
    try repo_dir.writeFile(testing.io, .{ .sub_path = file_name, .data = content });
    _ = try test_git_ok(arena, repo_path, &.{ "add", file_name });
    _ = try test_git_ok(arena, repo_path, &.{ "commit", "-m", msg });
    return test_git_ok(arena, repo_path, &.{ "rev-parse", "HEAD" });
}

test "commitments S3: green gate tag verifies ancestor merged commitments and closes requests" {
    var repo_tmp = testing.tmpDir(.{});
    defer repo_tmp.cleanup();

    var repo_buf: [256]u8 = undefined;
    const repo_path = try std.mem.print(&repo_buf, ".zig-cache/tmp/{s}", .{&repo_tmp.sub_path});

    var f: Fixture = undefined;
    try f.open_with_root(.main, false, repo_path);
    defer f.deinit();
    f.coord.backlog_project = "p1";

    const arena = f.arena_state.allocator();
    _ = try test_git_ok(arena, repo_path, &.{ "init", "-b", "main" });
    _ = try test_git_ok(arena, repo_path, &.{ "config", "user.email", "test@example.com" });
    _ = try test_git_ok(arena, repo_path, &.{ "config", "user.name", "Test User" });
    _ = try test_git_ok(arena, repo_path, &.{ "config", "commit.gpgsign", "false" });
    _ = try test_git_ok(arena, repo_path, &.{ "config", "tag.gpgsign", "false" });
    _ = try test_git_ok(arena, repo_path, &.{ "config", "core.hooksPath", "/dev/null" });

    // History: R -> C -> S -> F on main, and R -> D on a side branch.
    const sha_r = try test_git_commit(arena, repo_tmp.dir, repo_path, "r.txt", "root\n", "root");
    const sha_c = try test_git_commit(arena, repo_tmp.dir, repo_path, "c.txt", "c\n", "commit C");
    const sha_s = try test_git_commit(arena, repo_tmp.dir, repo_path, "s.txt", "s\n", "commit S");
    const sha_f = try test_git_commit(arena, repo_tmp.dir, repo_path, "f.txt", "f\n", "commit F");

    _ = try test_git_ok(arena, repo_path, &.{ "checkout", "-b", "side", sha_r });
    const sha_d = try test_git_commit(arena, repo_tmp.dir, repo_path, "d.txt", "d\n", "commit D");
    _ = try test_git_ok(arena, repo_path, &.{ "checkout", "main" });

    // Tag green/S on S (same ref written by `zig build gate -Dgate_tag`).
    const green_s = try arena.print("green/{s}", .{sha_s});
    _ = try test_git_ok(arena, repo_path, &.{ "tag", green_s, sha_s });

    try backlog.ensure(f.coord.planner_db);
    try commitments.ensure(f.coord.db);

    const req_c = (try backlog.add(f.coord.planner_db, "p1", .{
        .kind = .request,
        .text = "Merged at ancestor C",
        .actor = .user,
    }, 10)).ok;
    const req_s = (try backlog.add(f.coord.planner_db, "p1", .{
        .kind = .request,
        .text = "Merged at equal S",
        .actor = .user,
    }, 11)).ok;
    const req_d = (try backlog.add(f.coord.planner_db, "p1", .{
        .kind = .request,
        .text = "Merged at side branch D",
        .actor = .user,
    }, 12)).ok;
    const req_f = (try backlog.add(f.coord.planner_db, "p1", .{
        .kind = .request,
        .text = "Merged at descendant F after gate",
        .actor = .user,
    }, 13)).ok;

    const cid_c = (try commitments.add(f.coord.db, .{
        .text = "Ancestor C item",
        .kind = .fix,
        .source = .{ .user_message = req_c },
    }, 20)).ok;
    const cid_s = (try commitments.add(f.coord.db, .{
        .text = "Equal S item",
        .kind = .fix,
        .source = .{ .user_message = req_s },
    }, 21)).ok;
    const cid_d = (try commitments.add(f.coord.db, .{
        .text = "Side branch D item",
        .kind = .fix,
        .source = .{ .user_message = req_d },
    }, 22)).ok;
    const cid_f = (try commitments.add(f.coord.db, .{
        .text = "Descendant F item",
        .kind = .fix,
        .source = .{ .user_message = req_f },
    }, 23)).ok;
    const cid_parts = (try commitments.add(f.coord.db, .{
        .text = "Partial item with ancestor code and open wiring",
        .kind = .feature,
        .source = .{ .decision = "docs/decisions/p.md" },
        .parts = &.{ .code, .wiring },
    }, 24)).ok;

    const ok_res: commitments.Result(void) = .{ .ok = {} };
    try testing.expectEqual(
        ok_res,
        try commitments.set_state(
            f.coord.db,
            arena,
            cid_c,
            .{ .merged = .{ .commit = sha_c } },
            .user,
            null,
            30,
        ),
    );
    try testing.expectEqual(
        ok_res,
        try commitments.set_state(
            f.coord.db,
            arena,
            cid_s,
            .{ .merged = .{ .commit = sha_s } },
            .user,
            null,
            31,
        ),
    );
    try testing.expectEqual(
        ok_res,
        try commitments.set_state(
            f.coord.db,
            arena,
            cid_d,
            .{ .merged = .{ .commit = sha_d } },
            .user,
            null,
            32,
        ),
    );
    try testing.expectEqual(
        ok_res,
        try commitments.set_state(
            f.coord.db,
            arena,
            cid_f,
            .{ .merged = .{ .commit = sha_f } },
            .user,
            null,
            33,
        ),
    );
    try testing.expectEqual(
        ok_res,
        try commitments.set_part_state(
            f.coord.db,
            cid_parts,
            .code,
            .{ .merged = .{ .commit = sha_c } },
            .user,
            null,
            34,
        ),
    );

    // First host check sees the green/S tag: reconciles merged rows before reporting.
    const chk = try f.run("return commitment{check=true}");
    try testing.expect(std.mem.find(u8, chk, "Ancestor C item") == null);
    try testing.expect(std.mem.find(u8, chk, "Equal S item") == null);
    try testing.expect(std.mem.find(u8, chk, "Side branch D item") != null);
    try testing.expect(std.mem.find(u8, chk, "Descendant F item") != null);

    // Ancestor C -> verified{C, "green/S"} and request row done{C}.
    const got_c = (try commitments.get(f.coord.db, arena, cid_c)).?;
    try testing.expectEqual(commitments.StateTag.verified, std.meta.activeTag(got_c.state));
    try testing.expectEqualStrings(sha_c, got_c.state.verified.commit);
    try testing.expectEqualStrings(green_s, got_c.state.verified.@"test");
    const got_req_c = (try backlog.get(f.coord.planner_db, arena, "p1", req_c)).?;
    try testing.expectEqual(backlog.State.done, got_req_c.state);
    try testing.expectEqualStrings(sha_c, got_req_c.done_ref);

    // Equal S -> verified{S, "green/S"} and request row done{S}.
    const got_s = (try commitments.get(f.coord.db, arena, cid_s)).?;
    try testing.expectEqual(commitments.StateTag.verified, std.meta.activeTag(got_s.state));
    try testing.expectEqualStrings(sha_s, got_s.state.verified.commit);
    try testing.expectEqualStrings(green_s, got_s.state.verified.@"test");
    const got_req_s = (try backlog.get(f.coord.planner_db, arena, "p1", req_s)).?;
    try testing.expectEqual(backlog.State.done, got_req_s.state);
    try testing.expectEqualStrings(sha_s, got_req_s.done_ref);

    // Non-ancestor D and post-gate descendant F stay merged and their request rows stay open.
    const got_d = (try commitments.get(f.coord.db, arena, cid_d)).?;
    try testing.expectEqual(commitments.StateTag.merged, std.meta.activeTag(got_d.state));
    try testing.expectEqualStrings(sha_d, got_d.state.merged.commit);
    try testing.expectEqual(
        backlog.State.open,
        (try backlog.get(f.coord.planner_db, arena, "p1", req_d)).?.state,
    );

    const got_f = (try commitments.get(f.coord.db, arena, cid_f)).?;
    try testing.expectEqual(commitments.StateTag.merged, std.meta.activeTag(got_f.state));
    try testing.expectEqualStrings(sha_f, got_f.state.merged.commit);
    try testing.expectEqual(
        backlog.State.open,
        (try backlog.get(f.coord.planner_db, arena, "p1", req_f)).?.state,
    );

    // Part `code` at ancestor C becomes verified, while `wiring` and parent stay open.
    const got_parts = (try commitments.get(f.coord.db, arena, cid_parts)).?;
    try testing.expectEqual(commitments.StateTag.open, std.meta.activeTag(got_parts.state));
    try testing.expectEqual(@as(usize, 2), got_parts.parts.len);
    try testing.expectEqual(
        commitments.StateTag.verified,
        std.meta.activeTag(got_parts.parts[0].state),
    );
    try testing.expectEqualStrings(sha_c, got_parts.parts[0].state.verified.commit);
    try testing.expectEqualStrings(green_s, got_parts.parts[0].state.verified.@"test");
    try testing.expectEqual(
        commitments.StateTag.open,
        std.meta.activeTag(got_parts.parts[1].state),
    );

    // Tag green/F on F: query{from="commitments"} reconciles on first sight without check=true.
    const green_f = try arena.print("green/{s}", .{sha_f});
    _ = try test_git_ok(arena, repo_path, &.{ "tag", green_f, sha_f });
    const q_script = try arena.print(
        \\local row = query{{
        \\  from='commitments',
        \\  where={{id={d}}},
        \\  select={{'state_tag', 'commit', 'test'}},
        \\}}.rows[1]
        \\assert(row.state_tag == 'verified', 'expected verified, got ' .. tostring(row.state_tag))
        \\assert(row.commit == '{s}')
        \\assert(row.test == '{s}')
        \\return 'ok'
    , .{ cid_f, sha_f, green_f });
    try testing.expectEqualStrings("ok", try f.run(q_script));
    const got_req_f = (try backlog.get(f.coord.planner_db, arena, "p1", req_f)).?;
    try testing.expectEqual(backlog.State.done, got_req_f.state);
    try testing.expectEqualStrings(sha_f, got_req_f.done_ref);
}

test "commitments S3: on_green_gate checks ancestry, parts guard and request close" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var repo_buf: [256]u8 = undefined;
    const repo = try std.mem.print(&repo_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try test_git_ok(arena, repo, &.{ "init", "-b", "main" });
    _ = try test_git_ok(arena, repo, &.{ "config", "user.email", "test@example.com" });
    _ = try test_git_ok(arena, repo, &.{ "config", "user.name", "Test User" });
    _ = try test_git_ok(arena, repo, &.{ "config", "commit.gpgsign", "false" });
    _ = try test_git_ok(arena, repo, &.{ "config", "tag.gpgsign", "false" });
    _ = try test_git_ok(arena, repo, &.{ "config", "core.hooksPath", "/dev/null" });
    const sha_r = try test_git_commit(arena, tmp.dir, repo, "r.txt", "r\n", "root");
    const sha_c = try test_git_commit(arena, tmp.dir, repo, "c.txt", "c\n", "commit C");
    const sha_s = try test_git_commit(arena, tmp.dir, repo, "s.txt", "s\n", "commit S");
    _ = try test_git_ok(arena, repo, &.{ "checkout", "-b", "side", sha_r });
    const sha_d = try test_git_commit(arena, tmp.dir, repo, "d.txt", "d\n", "commit D");
    _ = try test_git_ok(arena, repo, &.{ "checkout", "main" });

    var refusal: store.Refusal = .{};
    var pdb = try store.open(.project, ":memory:", .read_write, &refusal);
    defer pdb.close();
    try commitments.ensure(pdb);

    var planner = try store.open(.planner, ":memory:", .read_write, &refusal);
    defer planner.close();
    try backlog.ensure(planner);

    const req_c = (try backlog.add(planner, "p1", .{
        .kind = .request,
        .text = "Merged at C",
        .actor = .user,
    }, 10)).ok;
    const cid_c = (try commitments.add(pdb, .{
        .text = "Ancestor C",
        .kind = .fix,
        .source = .{ .user_message = req_c },
    }, 11)).ok;
    const cid_d = (try commitments.add(pdb, .{
        .text = "Non-ancestor D",
        .kind = .fix,
        .source = .{ .decision = "d.md" },
    }, 12)).ok;
    const cid_mixed = (try commitments.add(pdb, .{
        .text = "Mixed parts parent",
        .kind = .feature,
        .source = .{ .decision = "m.md" },
        .parts = &.{ .code, .wiring },
    }, 13)).ok;

    _ = try commitments.set_state(
        pdb,
        arena,
        cid_c,
        .{ .merged = .{ .commit = sha_c } },
        .user,
        null,
        20,
    );
    _ = try commitments.set_state(
        pdb,
        arena,
        cid_d,
        .{ .merged = .{ .commit = sha_d } },
        .user,
        null,
        21,
    );
    _ = try commitments.set_part_state(
        pdb,
        cid_mixed,
        .code,
        .{ .merged = .{ .commit = sha_c } },
        .user,
        null,
        22,
    );
    _ = try commitments.set_part_state(
        pdb,
        cid_mixed,
        .wiring,
        .{ .merged = .{ .commit = sha_d } },
        .user,
        null,
        23,
    );
    _ = try commitments.set_state(
        pdb,
        arena,
        cid_mixed,
        .{ .merged = .{ .commit = sha_c } },
        .user,
        null,
        24,
    );

    const rep = try commitments.on_green_gate(
        pdb,
        planner,
        arena,
        testing.io,
        repo,
        "p1",
        sha_s,
        30,
    );
    try testing.expectEqual(@as(usize, 1), rep.verified_parts.len);
    try testing.expectEqual(cid_mixed, rep.verified_parts[0].commitment);
    try testing.expectEqual(commitments.PartKind.code, rep.verified_parts[0].kind);
    try testing.expectEqual(@as(usize, 1), rep.verified_commitments.len);
    try testing.expectEqual(cid_c, rep.verified_commitments[0]);
    try testing.expectEqual(@as(usize, 1), rep.closed_requests.len);
    try testing.expectEqual(req_c, rep.closed_requests[0]);

    const want_test = try arena.print("green/{s}", .{sha_s});
    const got_c = (try commitments.get(pdb, arena, cid_c)).?;
    try testing.expectEqual(commitments.StateTag.verified, std.meta.activeTag(got_c.state));
    try testing.expectEqualStrings(sha_c, got_c.state.verified.commit);
    try testing.expectEqualStrings(want_test, got_c.state.verified.@"test");

    const got_d = (try commitments.get(pdb, arena, cid_d)).?;
    try testing.expectEqual(commitments.StateTag.merged, std.meta.activeTag(got_d.state));

    // Parent with unverified `wiring` part stays merged even though its own commit is ancestor C.
    const got_mixed = (try commitments.get(pdb, arena, cid_mixed)).?;
    try testing.expectEqual(commitments.StateTag.merged, std.meta.activeTag(got_mixed.state));
    try testing.expectEqual(
        commitments.StateTag.verified,
        std.meta.activeTag(got_mixed.parts[0].state),
    );
    try testing.expectEqual(
        commitments.StateTag.merged,
        std.meta.activeTag(got_mixed.parts[1].state),
    );
}

test "commitments S4: file=PATH imports queue markdown once and skips duplicates" {
    var ws = testing.tmpDir(.{});
    defer ws.cleanup();
    const io = testing.io;
    const root = try ws.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    try ws.dir.createDirPath(io, ".ymir/local/runs");
    const queue_rel = ".ymir/local/runs/queue-test.md";
    const queue_v1 =
        \\# Lane queue
        \\
        \\## Live
        \\- Live note must not be imported when Queue section exists
        \\
        \\## Queue (test)
        \\0a. HOOK-LOCK (user bug): fix provider hook deadlock
        \\1. BENCH-SUITE: add micro benchmark run
        \\- QUERY-DOC: update docs for query syntax
        \\- [ ] Add queue import support
        \\  with wrapped continuation line
        \\- [x] Already finished item must be skipped
        \\```
        \\- Fenced code item must be skipped
        \\```
        \\
        \\## State
        \\- State note must not be imported
        \\
    ;
    try ws.dir.writeFile(io, .{ .sub_path = queue_rel, .data = queue_v1 });
    try ws.dir.writeFile(io, .{
        .sub_path = "simple.md",
        .data = "# Tasks\n- Remove dead helper\n2. Tune prompt copy\n",
    });
    try ws.dir.writeFile(io, .{
        .sub_path = "empty.md",
        .data = "# Empty\nJust prose, no list items.\n",
    });

    var f: Fixture = undefined;
    try f.open_with_root(.main, false, root);
    defer f.deinit();

    const out1 = try f.run(
        \\local r1 = commitment{file='.ymir/local/runs/queue-test.md'}
        \\assert(r1.file == '.ymir/local/runs/queue-test.md', tostring(r1.file))
        \\assert(r1.added == 4 and r1.skipped == 0, r1.text)
        \\assert(#r1.ids == 4 and #r1.existing_ids == 0)
        \\assert(r1.commitments[1].kind == 'fix', tostring(r1.commitments[1].kind))
        \\assert(r1.commitments[1].source.decision == '.ymir/local/runs/queue-test.md')
        \\assert(r1.commitments[2].kind == 'bench', tostring(r1.commitments[2].kind))
        \\assert(r1.commitments[3].kind == 'text', tostring(r1.commitments[3].kind))
        \\assert(r1.commitments[4].kind == 'feature', tostring(r1.commitments[4].kind))
        \\assert(
        \\  r1.commitments[4].text == 'Add queue import support with wrapped continuation line',
        \\  r1.commitments[4].text
        \\)
        \\
        \\-- Importing the exact same file again adds 0 and skips all 4.
        \\local r2 = commitment{file='.ymir/local/runs/queue-test.md'}
        \\assert(r2.added == 0 and r2.skipped == 4, r2.text)
        \\assert(#r2.ids == 0 and #r2.existing_ids == 4)
        \\
        \\-- Relative dot-slash variant maps to the same canonical file key.
        \\local r3 = commitment{file='./.ymir/local/runs/queue-test.md'}
        \\assert(r3.added == 0 and r3.skipped == 4, r3.text)
        \\
        \\local q = query{from='commitments'}
        \\assert(q.count == 4, 'expected 4 rows, got ' .. tostring(q.count))
        \\
        \\-- Own #1 so we verify moved items are still not re-imported.
        \\commitment{id=r1.ids[1], state='owned', run='yw_owner1'}
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out1);

    // Append one new item and re-import: only the new item is added; owned #1 stays owned.
    const queue_updated =
        \\# Lane queue
        \\
        \\## Queue (test)
        \\1. HOOK-LOCK (user bug): fix provider hook deadlock
        \\2. BENCH-SUITE: add micro benchmark run
        \\- QUERY-DOC: update docs for query syntax
        \\- [ ] Add queue import support with wrapped continuation line
        \\- CLEANUP-OLD: remove unused cache
        \\
    ;
    try ws.dir.writeFile(io, .{ .sub_path = queue_rel, .data = queue_updated });

    const out2 = try f.run(
        \\local r4 = commitment{file='.ymir/local/runs/queue-test.md'}
        \\assert(r4.added == 1 and r4.skipped == 4, r4.text)
        \\assert(r4.commitments[1].kind == 'cleanup', tostring(r4.commitments[1].kind))
        \\
        \\-- Simple file without a Queue heading imports all list items; kind override applies.
        \\local rs = commitment{file='simple.md', kind='fix'}
        \\assert(rs.added == 2 and rs.skipped == 0, rs.text)
        \\assert(rs.commitments[1].kind == 'fix' and rs.commitments[2].kind == 'fix')
        \\local rs2 = commitment{file='simple.md', kind='fix'}
        \\assert(rs2.added == 0 and rs2.skipped == 2, rs2.text)
        \\
        \\-- Refusals: missing file, empty path, file with no items, invalid kind.
        \\local ok_miss, msg_miss = pcall(commitment, {file='no-such-queue.md'})
        \\assert(not ok_miss and msg_miss:find('cannot read file', 1, true) ~= nil, msg_miss)
        \\local ok_blank, msg_blank = pcall(commitment, {file='   '})
        \\assert(not ok_blank and msg_blank == 'commitment: file path must not be empty', msg_blank)
        \\local ok_empty, msg_empty = pcall(commitment, {file='empty.md'})
        \\assert(not ok_empty and msg_empty:find('no queue items found', 1, true) ~= nil, msg_empty)
        \\local ok_kind, msg_kind = pcall(commitment, {file='simple.md', kind='nope'})
        \\assert(not ok_kind and msg_kind:find('invalid kind', 1, true) ~= nil, msg_kind)
        \\
        \\local q = query{from='commitments', order='id'}
        \\assert(q.count == 7, 'expected 7 rows, got ' .. tostring(q.count))
        \\assert(q.rows[1].state_tag == 'owned', tostring(q.rows[1].state_tag))
        \\return 'ok'
    );
    try testing.expectEqualStrings("ok", out2);
}

test "commitments S4: on_lane_merge lists unowned open items and stays empty when none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var refusal: store.Refusal = .{};
    var pdb = try store.open(.project, ":memory:", .read_write, &refusal);
    defer pdb.close();

    // 1. Owned lane merges with no unowned open commitments -> unowned_open empty, summary "".
    const c_lane = (try commitments.add(pdb, .{
        .text = "Owned lane work",
        .kind = .feature,
        .source = .{ .decision = "docs/lane.md" },
        .run = "yw_m1",
    }, 10)).ok;
    const rep0 = try commitments.on_lane_merge(pdb, null, arena, "p1", "yw_m1", "sha1", 20);
    try testing.expectEqual(@as(usize, 1), rep0.merged_commitments.len);
    try testing.expectEqual(c_lane, rep0.merged_commitments[0]);
    try testing.expectEqual(@as(usize, 0), rep0.unowned_open.len);
    try testing.expectEqualStrings(
        "",
        try commitments.format_unowned_open_summary(arena, rep0.unowned_open),
    );

    // 2. Add 4 unowned open items (including one long text) and merge another lane.
    _ = (try commitments.add(pdb, .{
        .text = "Fix hook lock",
        .kind = .fix,
        .source = .{ .decision = "q.md" },
    }, 21)).ok;
    _ = (try commitments.add(pdb, .{
        .text = "Add bench suite",
        .kind = .bench,
        .source = .{ .decision = "q.md" },
    }, 22)).ok;
    _ = (try commitments.add(pdb, .{
        .text = "A very long commitment description that exceeds sixty bytes " ++
            "so truncation keeps it short",
        .kind = .feature,
        .source = .{ .decision = "q.md" },
    }, 23)).ok;
    _ = (try commitments.add(pdb, .{
        .text = "Fourth open item",
        .kind = .cleanup,
        .source = .{ .decision = "q.md" },
    }, 24)).ok;
    _ = (try commitments.add(pdb, .{
        .text = "Second lane work",
        .kind = .fix,
        .source = .{ .decision = "docs/lane2.md" },
        .run = "yw_m2",
    }, 25)).ok;

    const rep1 = try commitments.on_lane_merge(pdb, null, arena, "p1", "yw_m2", "sha2", 30);
    const chk = try commitments.check(pdb, arena);
    try testing.expectEqual(chk.unowned_open.len, rep1.unowned_open.len);
    try testing.expectEqual(@as(usize, 4), rep1.unowned_open.len);

    const summary = try commitments.format_unowned_open_summary(arena, rep1.unowned_open);
    try testing.expect(std.mem.startsWith(
        u8,
        summary,
        "open unowned commitments (4): #2 Fix hook lock, #3 Add bench suite, #4 ",
    ));
    try testing.expect(std.mem.endsWith(u8, summary, "... (+1 more)"));
    try testing.expect(std.mem.find(u8, summary, "Fourth open item") == null);
    try testing.expect(std.unicode.utf8ValidateSlice(summary));
}
