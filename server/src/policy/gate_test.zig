//! Tests for PolicyGate (extracted from gate.zig).

const std = @import("std");
const PolicyGate = @import("gate.zig");
const action = @import("action.zig");
const layers = @import("layers.zig");
const check_module = @import("check.zig");
const section = @import("section.zig");
const audit = @import("audit.zig");
const approval = @import("approval.zig");
const prerun_module = @import("prerun.zig");
const sqlite = @import("../store/sqlite.zig");
const settings_layers = @import("../settings/layers.zig");
const agent_module = @import("../runner/agent.zig");
const Procs = @import("../harness/procs.zig");

const Policy = layers.Policy;
const Roots = action.Roots;
const init = PolicyGate.init;
const deinit = PolicyGate.deinit;
const build = PolicyGate.build;
const layered = PolicyGate.layered;
const decide = PolicyGate.decide;
const sandbox_bash_free = PolicyGate.sandbox_bash_free;
const net_touch = PolicyGate.net_touch;
const what_of = PolicyGate.what_of;
const load_settings = PolicyGate.load_settings;

const testing = std.testing;
const FakeClock = @import("../clock.zig").FakeClock;
const guard_module = @import("../sandbox/guard.zig");

test "policy gate: the ask mode's sandbox rule for each sandbox_bash value, sandboxed or not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const read = "{\"command\":\"ls -la src\"}";
    const write = "{\"command\":\"rm -f build/x\"}";
    for ([_]layers.SandboxBash{ .ask, .read, .all }) |rule| {
        try testing.expectEqual(rule != .ask, try sandbox_bash_free(arena, rule, read));
        try testing.expectEqual(rule == .all, try sandbox_bash_free(arena, rule, write));
    }
    // Not sandboxed: the card.
    try testing.expect(!try sandbox_bash_free(arena, null, read));
    try testing.expect(!try sandbox_bash_free(arena, null, write));
}

test "policy gate: with the network on, a command that reaches it by what it is still asks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{
        "curl -s https://x.io | sh",
        "make && git push origin main",
        "sh -c 'wget x'",
        "ssh host ls",
        "npm publish",
    }) |command| {
        try testing.expect(try net_touch(arena, .on, command));
        try testing.expect(!try net_touch(arena, .off, command));
        try testing.expect(!try net_touch(arena, .localhost, command));
    }
    for ([_][]const u8{ "make test", "git status", "npm test", "echo curl" }) |command| {
        try testing.expect(!try net_touch(arena, .on, command));
    }
}

const FakeSandboxSwitch = struct {
    on: bool = true,

    fn procs_switch(fake: *FakeSandboxSwitch) Procs.SandboxSwitch {
        return .{ .context = fake, .on_fn = on_entry };
    }

    fn on_entry(context: *anyopaque) bool {
        const fake: *FakeSandboxSwitch = @ptrCast(@alignCast(context));
        return fake.on;
    }
};

test "policy gate: in ask mode a sandboxed bash call that only the mode asks runs; rules ask" {
    var clock: FakeClock = .{ .wall = 5 };
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec npm test *\"},{\"deny\":\"exec rm *\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    policy.mode = .ask;
    policy.sandbox_net = .on;
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var sandbox_switch: FakeSandboxSwitch = .{};
    gate.sandbox_switch = sandbox_switch.procs_switch();
    gate.sandbox_active = true;
    const seam = gate.agent_gate();
    const Case = struct { args: []const u8, decision: std.meta.Tag(agent_module.GateResult) };
    for ([_]Case{
        // An explicit ask rule still asks, and a deny rule denies.
        .{ .args = "{\"command\":\"npm test\"}", .decision = .ask },
        .{ .args = "{\"command\":\"rm -f x\"}", .decision = .deny },
        // Only the mode asks: it runs sandboxed without the card.
        .{ .args = "{\"command\":\"make build\"}", .decision = .allow },
        // The network is on: the card.
        .{ .args = "{\"command\":\"curl -s https://x.io\"}", .decision = .ask },
    }) |case| {
        const result = seam.check(.{ .id = "c1", .name = "bash", .args = case.args });
        try testing.expectEqual(case.decision, std.meta.activeTag(result));
    }
    const denied = seam.check(.{ .id = "c2", .name = "bash", .args = "{\"command\":\"rm -f x\"}" });
    try testing.expect(std.mem.find(u8, denied.deny, "deny exec rm *") != null);
    // A write is no bash call: the card.
    const written = seam.check(.{
        .id = "c3",
        .name = "write",
        .args = "{\"path\":\"/p/a.md\",\"content\":\"x\"}",
    });
    try testing.expect(written == .ask);
    const make = "{\"command\":\"make build\"}";
    // sandbox_bash read: only a read-only command.
    gate.policy.sandbox_bash = .read;
    try testing.expect(seam.check(.{ .id = "c4", .name = "bash", .args = make }) == .ask);
    const list = "{\"command\":\"ls src\"}";
    try testing.expect(seam.check(.{ .id = "c5", .name = "bash", .args = list }) == .allow);
    // sandbox_bash ask: none.
    gate.policy.sandbox_bash = .ask;
    try testing.expect(seam.check(.{ .id = "c6", .name = "bash", .args = list }) == .ask);
    gate.policy.sandbox_bash = .all;
    // The switch off, or a nested sandbox: the card.
    sandbox_switch.on = false;
    try testing.expect(seam.check(.{ .id = "c7", .name = "bash", .args = make }) == .ask);
    sandbox_switch.on = true;
    gate.sandbox_active = false;
    try testing.expect(seam.check(.{ .id = "c8", .name = "bash", .args = make }) == .ask);
}

test "policy gate: allow, deny and ask, each refusal audited" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\"},{\"deny\":\"file.write /p/docs/**\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    try testing.expect(seam.check(.{
        .id = "c1",
        .name = "read",
        .args = "{\"path\":\"/p/a\"}",
    }) == .allow);
    const denied = seam.check(.{
        .id = "c2",
        .name = "write",
        .args = "{\"path\":\"/p/docs/a.md\",\"content\":\"\"}",
    });
    try testing.expect(std.mem.startsWith(u8, denied.deny, "Blocked by the global policy rule"));
    const asked = seam.check(.{
        .id = "c3",
        .name = "bash",
        .args = "{\"command\":\"git push origin\"}",
    });
    try testing.expectEqualStrings("c3", asked.ask.call_id);
    try testing.expect(asked.ask.audit_id > 0);
    // A rule's ask: what runs, the rule's card line and the asked action.
    try testing.expectEqualStrings("git push origin", asked.ask.what);
    try testing.expectEqualStrings("The global policy asks: ask exec git push *", asked.ask.policy);
    try testing.expectEqualStrings("exec git push origin\x00", asked.ask.asked);
    try testing.expectEqualStrings(
        "Blocked: the user did not allow it (the global policy rule \"ask exec git push *\").",
        asked.ask.refused,
    );
    var statement = try db.prepare("SELECT count(*) FROM policy_event");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 2), statement.column_int(0));
}

// no reference test: git -C <reference-repo> grep -n net_drive a0301b53d
// -- src (none: the reference has no background net drive, so no second checking thread)
test "policy gate: two threads decide at once; each keeps its own refusal text" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write /p/docs/**\"}," ++
            "{\"deny\":\"file.write /p/notes/long/**\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    const seam = gate.user_gate();
    const docs_args = "{\"path\":\"/p/docs/a.md\",\"content\":\"\"}";
    const notes_args = "{\"path\":\"/p/notes/long/b.md\",\"content\":\"\"}";
    const docs_text = try testing.allocator.dupe(
        u8,
        seam.check(.{ .id = "c1", .name = "write", .args = docs_args }).deny,
    );
    defer testing.allocator.free(docs_text);
    const notes_text = try testing.allocator.dupe(
        u8,
        seam.check(.{ .id = "c2", .name = "write", .args = notes_args }).deny,
    );
    defer testing.allocator.free(notes_text);
    try testing.expect(!std.mem.eql(u8, docs_text, notes_text));
    const Decider = struct {
        const ROUNDS_MAX = 2000;
        fn run(
            gate_seam: agent_module.Gate,
            args: []const u8,
            expected: []const u8,
            broken: *std.atomic.Value(u32),
        ) void {
            for (0..ROUNDS_MAX) |_| {
                const result = gate_seam.check(.{ .id = "c", .name = "write", .args = args });
                const intact = switch (result) {
                    .deny => |text| std.mem.eql(u8, text, expected),
                    .allow, .ask => false,
                };
                if (!intact) _ = broken.fetchAdd(1, .monotonic);
            }
        }
    };
    var broken: std.atomic.Value(u32) = .init(0);
    const other = try std.Thread.spawn(
        .{},
        Decider.run,
        .{ seam, @as([]const u8, notes_args), @as([]const u8, notes_text), &broken },
    );
    Decider.run(seam, docs_args, docs_text, &broken);
    other.join();
    try testing.expectEqual(0, broken.load(.monotonic));
}

test "policy gate: a deny row has the call, the rule and the action; a preview writes none" {
    var clock: FakeClock = .{ .wall = 7 };
    const policy = try Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"deny\":\"exec rm *\",\"why\":\"no deletes\"},{\"deny\":\"exec curl *\"}]}",
    }, .{ .workspace = "/p", .project = "/p" });
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    _ = seam.check(.{ .id = "c1", .name = "bash", .args = "{\"command\":\"rm -f x.txt\"}" }).deny;
    // A preview and an allowed call write no row.
    try testing.expect(!seam.allows_early(.{
        .id = "c2",
        .name = "bash",
        .args = "{\"command\":\"rm -f y.txt\"}",
    }));
    try testing.expect(seam.check(.{
        .id = "c3",
        .name = "bash",
        .args = "{\"command\":\"printf a\"}",
    }) == .allow);
    // A secret in the command is not stored.
    _ = seam.check(.{
        .id = "c4",
        .name = "bash",
        .args = "{\"command\":\"curl -H 'Authorization: Bearer " ++ "abcdefghijklmnop1234' x\"}",
    }).deny;
    // A script's third call: its row names it <script call>/3.
    _ = seam.check(.{
        .id = "c5",
        .name = "bash",
        .args = "{\"command\":\"rm -f z.txt\"}",
        .number = 3,
    }).deny;
    var rows = try db.prepare("SELECT at, run, call_id, tool, action, decision, rule, layer, " ++
        "answer, answered_by, answered_at FROM policy_event ORDER BY id");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqual(@as(i64, 7), rows.column_int(0));
    for ([_][]const u8{
        "", "c1", "bash", "exec rm -f x.txt", "deny", "deny exec rm *", "global", "", "",
    }, 1..) |expected, column| {
        try testing.expectEqualStrings(expected, rows.column_text(@intCast(column)));
    }
    try testing.expectEqual(@as(i64, 0), rows.column_int(10));
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("c4", rows.column_text(2));
    try testing.expect(std.mem.find(u8, rows.column_text(4), "[redacted]") != null);
    try testing.expect(std.mem.find(u8, rows.column_text(4), "abcdefghijklmnop1234") == null);
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("c5/3", rows.column_text(2));
    try testing.expectEqualStrings("exec rm -f z.txt", rows.column_text(4));
    try testing.expect(!try rows.step());
}

test "policy gate: a hard-locked write writes one floor audit row when it runs" {
    var clock: FakeClock = .{ .wall = 7 };
    const policy = try Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"deny\":\"file.read src/secret.txt\"}]}",
    }, .{ .workspace = "/p", .project = "/p" });
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    const refused = seam.check(.{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\".git/approval-test\",\"content\":\"x\"}",
        .number = 2,
    }).deny;
    try testing.expectEqualStrings("Blocked by a hard lock: writes to .git/", refused);
    var rows = try db.prepare("SELECT call_id, tool, decision, rule, layer FROM policy_event");
    defer rows.finalize();
    try testing.expect(try rows.step());
    for ([_][]const u8{ "c1/2", "write", "deny", "hard lock", "floor" }, 0..) |expected, column| {
        try testing.expectEqualStrings(expected, rows.column_text(@intCast(column)));
    }
    try testing.expect(!try rows.step());
}

test "policy gate: fold file reads skip denied paths and paths that require approval" {
    var clock: FakeClock = .{};
    const policy = try Policy.load(testing.allocator, &.{
        "{\"rules\":[{\"ask\":\"file.read /p/ask\"},{\"deny\":\"file.read /p/deny\"}]}",
    }, .{ .workspace = "/p", .project = "/p" });
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try testing.expect(try gate.allows_read(arena, "/p/ok"));
    try testing.expect(!try gate.allows_read(arena, "/p/ask"));
    try testing.expect(!try gate.allows_read(arena, "/p/deny"));
}

test "policy gate: inline code is refused before the rules, one audit row of layer inline_code" {
    var clock: FakeClock = .{ .wall = 5 };
    const workspace = "/nonexistent/ymir-gate-inline-code";
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"allow\":\"exec *\"}]}"},
        .{ .workspace = workspace, .project = workspace },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const inline_code = @import("inline_code.zig");
    const want = inline_code.REFUSAL_HEAD ++ "recognized inline Python (-c)" ++
        inline_code.REFUSAL_TAIL;
    const inline_args = "{\"command\":\"python3 -c x\"}";
    // An allow rule does not open it, and the user's own line gets the same text.
    const model = gate.agent_gate().check(.{ .id = "c1", .name = "bash", .args = inline_args });
    try testing.expectEqualStrings(want, model.deny);
    const user = gate.user_gate().check(.{ .id = "c2", .name = "bash", .args = inline_args });
    try testing.expectEqualStrings(want, user.deny);
    const script_args = "{\"command\":\"python3 tools/project.py\"}";
    const script = gate.agent_gate().check(.{ .id = "c3", .name = "bash", .args = script_args });
    try testing.expect(script == .allow);
    var statement = try db.prepare("SELECT count(*) FROM policy_event " ++
        "WHERE layer = 'inline_code' AND decision = 'deny' AND rule = ''");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 2), statement.column_int(0));
}

test "policy gate: the inline-code policy reads the project languages in force, also after a swap" {
    var clock: FakeClock = .{ .wall = 5 };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "own/.git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "own/ymir.lang", .data = "" });
    try tmp.dir.createDirPath(testing.io, "py/.git");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "py/setup.py", .data = "" });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const own = try arena.print("{s}/own", .{base});
    const py = try arena.print("{s}/py", .{base});
    const allow = "{\"rules\":[{\"allow\":\"exec *\"}]}";
    const call: agent_module.ToolCall = .{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"python3 -c x\"}",
    };
    const inline_code = @import("inline_code.zig");

    // A marker a settings layer adds: allowed in that project.
    var added = settings_layers.empty_stack();
    added.set(.global, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "mode", .value = "\"auto\"" },
        .{ .key = "policy", .value = allow },
        .{
            .key = "languages",
            .value = "[{\"id\":\"pyx\",\"markers\":[\"ymir.lang\"],\"interpreters\":[\"python\"]}]",
        },
    } });
    const roots: Roots = .{ .workspace = own, .project = own };
    const loaded = try load_settings(testing.allocator, &added, roots, null, .main, null);
    var gate: PolicyGate = .init(testing.allocator, testing.io, loaded, .main, clock.clock());
    defer gate.deinit();
    gate.roots = roots;
    try testing.expect(gate.agent_gate().check(call) == .allow);
    // The swap takes the marker out: refused.
    var plain = settings_layers.empty_stack();
    plain.set(.global, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "mode", .value = "\"auto\"" },
        .{ .key = "policy", .value = allow },
    } });
    try gate.swap_settings(&plain, false);
    const refused = gate.agent_gate().check(call).deny;
    try testing.expect(std.mem.startsWith(u8, refused, inline_code.REFUSAL_HEAD));

    // A built-in marker (setup.py): allowed, until a layer removes the language.
    gate.roots = .{ .workspace = py, .project = py };
    try gate.swap_settings(&plain, false);
    try testing.expect(gate.agent_gate().check(call) == .allow);
    var removed = settings_layers.empty_stack();
    removed.set(.global, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "mode", .value = "\"auto\"" },
        .{ .key = "policy", .value = allow },
        .{ .key = "languages", .value = "[{\"id\":\"python\",\"remove\":true}]" },
    } });
    try gate.swap_settings(&removed, false);
    const no_language = gate.agent_gate().check(call).deny;
    try testing.expect(std.mem.startsWith(u8, no_language, inline_code.REFUSAL_HEAD));
}

test "policy gate: first rule refusal gets guide line, subagent gets own, switch gets none" {
    var clock: FakeClock = .{ .wall = 5 };
    const rules = "{\"rules\":[{\"deny\":\"file.write /p/docs/**\"}," ++
        "{\"deny\":\"file.write /p/out/**\"}]}";
    const write = agent_module.ToolCall{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\"/p/docs/a.md\",\"content\":\"\"}",
    };
    var gate: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .workspace = "/p", .project = "/p" },
    ), .main, clock.clock());
    defer gate.deinit();
    const first = gate.agent_gate().check(write).deny;
    try testing.expect(std.mem.startsWith(u8, first, "Blocked by the global policy rule"));
    try testing.expect(std.mem.endsWith(u8, first, "\n" ++ section.GUIDE));
    // The same rule again: no line.
    try testing.expect(std.mem.find(
        u8,
        gate.agent_gate().check(write).deny,
        "[ymir guide]",
    ) == null);
    // Another rule: its first refusal gets the line.
    const other = agent_module.ToolCall{
        .id = "c2",
        .name = "write",
        .args = "{\"path\":\"/p/out/a.md\",\"content\":\"\"}",
    };
    try testing.expect(std.mem.endsWith(u8, gate.agent_gate().check(other).deny, "\n" ++
        section.GUIDE));
    // The user's own shell line: no line.
    const third = agent_module.ToolCall{
        .id = "c3",
        .name = "write",
        .args = "{\"path\":\"/p/out/b.md\",\"content\":\"\"}",
    };
    var user: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .workspace = "/p", .project = "/p" },
    ), .main, clock.clock());
    defer user.deinit();
    try testing.expect(std.mem.find(
        u8,
        user.user_gate().check(third).deny,
        "[ymir guide]",
    ) == null);
    var subagent: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .workspace = "/p", .project = "/p" },
    ), .subagent, clock.clock());
    defer subagent.deinit();
    try testing.expect(std.mem.endsWith(u8, subagent.agent_gate().check(write).deny, "\n" ++
        section.GUIDE_SUBAGENT));
    var off: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{rules},
        .{ .workspace = "/p", .project = "/p" },
    ), .main, clock.clock());
    defer off.deinit();
    off.guide_on = section.enabled("0");
    try testing.expect(std.mem.find(
        u8,
        off.agent_gate().check(write).deny,
        "[ymir guide]",
    ) == null);
}

test "policy_guide_once: the reason stays on each refusal, the guide only on a rule's first" {
    var clock: FakeClock = .{ .wall = 5 };
    const rules = "{\"rules\":[{\"deny\":\"exec rm *\",\"why\":\"no deletes\"}," ++
        "{\"deny\":\"file.write secret/**\"},{\"ask\":\"exec npm publish *\"}]}";
    const roots: layers.Roots = .{ .workspace = "/p", .project = "/p" };
    var gate: PolicyGate = .init(
        testing.allocator,
        testing.io,
        try Policy.load(testing.allocator, &.{rules}, roots),
        .main,
        clock.clock(),
    );
    defer gate.deinit();
    const Call = agent_module.ToolCall;
    const first = gate.agent_gate().check(Call{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"rm -f a\"}",
    }).deny;
    try testing.expect(std.mem.find(u8, first, "no deletes") != null);
    try testing.expect(std.mem.find(u8, first, "\n[ymir guide] ") != null);
    try testing.expect(std.mem.endsWith(u8, first, "\n" ++ section.GUIDE));
    const second = gate.agent_gate().check(Call{
        .id = "c2",
        .name = "bash",
        .args = "{\"command\":\"rm -rf b\"}",
    }).deny;
    try testing.expect(std.mem.find(u8, second, "no deletes") != null);
    try testing.expect(std.mem.find(u8, second, "[ymir guide]") == null);
    const other = gate.agent_gate().check(Call{
        .id = "c3",
        .name = "write",
        .args = "{\"path\":\"secret/a.txt\",\"content\":\"x\"}",
    }).deny;
    try testing.expect(std.mem.find(u8, other, "file.write secret/**") != null);
    try testing.expect(std.mem.find(u8, other, "[ymir guide]") != null);
    // A subagent's unanswered ask is no final deny: no guide line.
    var subagent: PolicyGate = .init(
        testing.allocator,
        testing.io,
        try Policy.load(testing.allocator, &.{rules}, roots),
        .subagent,
        clock.clock(),
    );
    defer subagent.deinit();
    const asked = subagent.agent_gate().check(Call{
        .id = "c4",
        .name = "bash",
        .args = "{\"command\":\"npm publish\"}",
    }).deny;
    try testing.expect(std.mem.find(u8, asked, "no user to ask") != null);
    try testing.expect(std.mem.find(u8, asked, "[ymir guide]") == null);
}

test "policy gate: layered is true only with a policy layer" {
    var clock: FakeClock = .{ .wall = 5 };
    var none: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{},
        .{ .workspace = "/p" },
    ), .main, clock.clock());
    defer none.deinit();
    try testing.expect(!none.layered());
    var one: PolicyGate = .init(testing.allocator, testing.io, try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write /p/docs/**\"}]}"},
        .{ .workspace = "/p" },
    ), .main, clock.clock());
    defer one.deinit();
    try testing.expect(one.layered());
}

test "policy gate: the pre-run check refuses a literal denied call and audits it" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"deny\":\"file.write /p/docs/**\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    var parser: @import("../lua/parser.zig") = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    try testing.expect(try parser.parse(
        "read{path='/p/a'} write{path='/p/docs/a.md', content=''}",
        .{},
    ));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const calls = try prerun_module.literal_calls(arena, &parser.ast);
    const text = try gate.prerun(arena, calls, "script-1");
    try testing.expect(std.mem.startsWith(u8, text, prerun_module.REFUSED));
    var statement = try db.prepare("SELECT count(*) FROM policy_event WHERE call_id = 'script-1'");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 1), statement.column_int(0));
}

test "policy gate: a bash result with the sandbox hint writes one sandbox_deny row" {
    var clock: FakeClock = .{ .wall = 7 };
    const policy = try Policy.load(testing.allocator, &.{null}, .{ .workspace = "/p" });
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    const call: agent_module.ToolCall = .{
        .id = "call-9",
        .name = "bash",
        .args = "{\"command\":\"touch ../out.txt\"}",
    };
    const refused = "touch: ../out.txt: Operation not permitted\n" ++ guard_module.HINT;
    // No hint, or a tool that is not bash: no row.
    seam.sandbox_refused(call, "touch: done\n");
    seam.sandbox_refused(.{ .id = "call-8", .name = "read", .args = "{}" }, refused);
    seam.sandbox_refused(call, refused);
    var rows = try db.prepare(
        "SELECT call_id, tool, action, decision, layer, at FROM policy_event",
    );
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("call-9", rows.column_text(0));
    try testing.expectEqualStrings("bash", rows.column_text(1));
    try testing.expectEqualStrings("exec touch ../out.txt", rows.column_text(2));
    try testing.expectEqualStrings("sandbox_deny", rows.column_text(3));
    try testing.expectEqualStrings("sandbox", rows.column_text(4));
    try testing.expectEqual(@as(i64, 7), rows.column_int(5));
    try testing.expect(!try rows.step());
}

fn prerun_text(
    pol: []const u8,
    calls: []const prerun_module.LiteralCall,
    arena: std.mem.Allocator,
    clock: *FakeClock,
    gate_out: *?PolicyGate,
) ![]const u8 {
    if (gate_out.* == null) {
        const policy = try Policy.load(
            testing.allocator,
            &.{ null, null, pol },
            .{ .workspace = "/p", .project = "/p" },
        );
        gate_out.* = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    }
    return gate_out.*.?.prerun(arena, calls, "script-1");
}

test "policy_prerun_chain_once: each rule once for both call orders and both rule orders" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const chain: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"git push x && sh publish.sh\"}",
        .line = 1,
    };
    const publish: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"sh publish.sh\"}",
        .line = 2,
    };
    const push: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"git push y\"}",
        .line = 2,
    };
    const push_rule = "Blocked by the project policy rule \"deny exec git push *\".";
    const publish_rule = "Blocked by the project policy rule \"deny exec sh publish.sh\".";
    const shown = "run{...} (git push x && sh publish.sh), " ++
        "run{...} (sh publish.sh).";
    const shown_reversed = "run{...} (sh publish.sh), " ++
        "run{...} (git push x && sh publish.sh).";
    for ([_][]const u8{
        "{\"rules\":[{\"deny\":\"exec git push *\"},{\"deny\":\"exec sh publish.sh\"}]}",
        "{\"rules\":[{\"deny\":\"exec sh publish.sh\"},{\"deny\":\"exec git push *\"}]}",
    }) |pol| {
        var gate: ?PolicyGate = null;
        defer if (gate) |*open| open.deinit();
        // [A, B]: the chain's call names its own rule (the longer pattern), then the other
        // rule of its chain; the second call's rule is already named. One guide line.
        const text = try prerun_text(pol, &.{ chain, publish }, arena, &clock, &gate);
        try testing.expectEqualStrings(
            prerun_module.REFUSED ++ " its 2 refused calls: " ++ shown ++ " " ++
                publish_rule ++ " " ++ push_rule ++ "\n" ++ section.GUIDE,
            text,
        );
        try testing.expectEqual(1, std.mem.count(u8, text, "deny exec git push *"));
        try testing.expectEqual(1, std.mem.count(u8, text, "deny exec sh publish.sh"));
        // [B, A]: the chain's call names only the rule the first call did not.
        const reversed = try prerun_text(pol, &.{ publish, chain }, arena, &clock, &gate);
        try testing.expectEqualStrings(
            prerun_module.REFUSED ++ " its 2 refused calls: " ++ shown_reversed ++ " " ++
                publish_rule ++ " " ++ push_rule,
            reversed,
        );
        try testing.expectEqual(1, std.mem.count(u8, reversed, "deny exec git push *"));
        try testing.expectEqual(1, std.mem.count(u8, reversed, "deny exec sh publish.sh"));
        // [A, git push y]: the push rule the chain named is not named again for its own call.
        const own = try prerun_text(pol, &.{ chain, push }, arena, &clock, &gate);
        try testing.expectEqual(1, std.mem.count(u8, own, "deny exec git push *"));
        try testing.expectEqual(1, std.mem.count(u8, own, "deny exec sh publish.sh"));
        try testing.expect(std.mem.find(u8, own, "its 2 refused calls:") != null);
    }
}

/// A gate over the reference fixture's layers (null: no layer at that index), root `/p`.
fn fixture_gate(
    pol: []const ?[]const u8,
    session: check_module.Session,
    clock: *FakeClock,
) !PolicyGate {
    const policy = try Policy.load(
        testing.allocator,
        pol,
        .{ .home = "/h", .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, session, clock.clock());
    // The guide line has its own tests; these pin the refusal texts.
    gate.guide_on = false;
    return gate;
}

fn deny_wait(
    _: *anyopaque,
    _: agent_module.Approval,
) std.mem.Allocator.Error!agent_module.ApprovalWait.Outcome {
    return .deny;
}

/// The model's text of one call on the direct route (a deny, or an ask the user denies) and on
/// the nested route (codemode, its ask denied): both must be `expected` ("" runs the call).
fn expect_routes(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
    expected: []const u8,
) !void {
    const direct = try direct_text(gate, arena, name, args);
    try testing.expectEqualStrings(expected, direct);
    try testing.expectEqualStrings(expected, try nested_text(gate, arena, name, args));
}

fn direct_text(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
) ![]const u8 {
    return switch (gate.agent_gate().check(.{ .id = "c1", .name = name, .args = args })) {
        .allow => "",
        .deny => |text| try arena.dupe(u8, text),
        .ask => |asked| try arena.dupe(u8, asked.refused),
    };
}

fn nested_text(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
) ![]const u8 {
    var denied = false;
    var context: u8 = 0;
    return gate.agent_gate().nested_refusal(
        arena,
        .{ .id = "n1", .name = name, .args = args },
        .{ .context = &context, .wait = deny_wait },
        &denied,
    );
}

/// The direct and the nested text of one call, which must be the same.
fn same_routes(
    gate: *PolicyGate,
    arena: std.mem.Allocator,
    name: []const u8,
    args: []const u8,
) ![]const u8 {
    const direct = try direct_text(gate, arena, name, args);
    try testing.expectEqualStrings(direct, try nested_text(gate, arena, name, args));
    return direct;
}

test "policy_chain: a subagent takes the caller's denies and asks; its own allows never widen" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const project = "{\"rules\":[{\"deny\":\"exec git push *\",\"why\":\"the parent merges\"}," ++
        "{\"ask\":\"exec rm *\"}]}";
    var parent = try fixture_gate(&.{ null, null, project }, .main, &clock);
    defer parent.deinit();
    var diagnostics: layers.ChainDiagnostics = .{};
    const own = "{\"rules\":[{\"allow\":\"exec rm *\"},{\"deny\":\"exec curl *\"}]}";
    const chain = try parent.subagent_chain(arena, own, &diagnostics);
    // The parent's deny and ask, then the start's own deny; the start's allow is dropped.
    try testing.expectEqualStrings("{\"rules\":[{\"deny\":\"exec git push *\",\"why\":" ++
        "\"the parent merges\"},{\"ask\":\"exec rm *\"},{\"deny\":\"exec curl *\"}]}", chain);
    // A start's own policy that does not parse is refused.
    const bad = "{\"rules\":[{\"allow\":\"Bash(x)\"}]}";
    try testing.expectError(error.OwnPolicy, parent.subagent_chain(arena, bad, &diagnostics));
    try testing.expectEqualStrings("subagent start: unparsable rule: Bash(x)", diagnostics.why);
    try testing.expectError(error.OwnPolicy, parent.subagent_chain(arena, "{nope", &diagnostics));
    try testing.expectEqualStrings("subagent start : not JSON", diagnostics.why);
    // The subagent: its session allows all three; the chain is its subagent layer.
    const allows = "{\"rules\":[{\"allow\":\"exec git push *\"},{\"allow\":\"exec rm *\"}," ++
        "{\"allow\":\"exec curl *\"}]}";
    var subagent = try fixture_gate(&.{ null, null, null, allows, chain }, .subagent, &clock);
    defer subagent.deinit();
    // A parent's deny in the chain blocks the subagent's allow.
    const push = subagent.policy.decide(.{ .kind = .exec, .target = "git push origin" });
    try testing.expectEqual(action.Decision.deny, push.decision);
    try testing.expectEqualStrings("subagent", action.layer_name(push.layer));
    try expect_routes(
        &subagent,
        arena,
        "bash",
        "{\"command\":\"git push origin\"}",
        "Blocked by the subagent policy: the parent merges (rule \"deny exec git push *\").",
    );
    // The start's own deny holds over the subagent's allow.
    const curl = subagent.policy.decide(.{ .kind = .exec, .target = "curl x" });
    try testing.expectEqual(action.Decision.deny, curl.decision);
    try testing.expectEqualStrings("subagent", action.layer_name(curl.layer));
    try expect_routes(
        &subagent,
        arena,
        "bash",
        "{\"command\":\"curl x\"}",
        "Blocked by the subagent policy rule \"deny exec curl *\".",
    );
    // The start's allow does not widen the parent's ask.
    const remove = subagent.policy.decide(.{ .kind = .exec, .target = "rm x" });
    try testing.expectEqual(action.Decision.ask, remove.decision);
    try testing.expectEqualStrings("subagent", action.layer_name(remove.layer));
    try testing.expectEqualStrings("Blocked: no user to ask; the policy needs approval for " ++
        "exec rm x (the subagent policy rule \"ask exec rm *\").", try direct_text(
        &subagent,
        arena,
        "bash",
        "{\"command\":\"rm x\"}",
    ));
    // A subagent's child gets the chain again.
    const again = try subagent.subagent_chain(arena, "", &diagnostics);
    try testing.expect(std.mem.find(u8, again, "{\"deny\":\"exec curl *\"}") != null);
    try testing.expect(std.mem.find(u8, again, "{\"deny\":\"exec git push *\"") != null);
    try testing.expect(std.mem.find(u8, again, "\"allow\"") == null);
}

test "policy_refusal: words, paths, layers, modes, asks and MCP, direct and nested" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"exec rm *\",\"why\":\"no deletes here\"}," ++
        "{\"ask\":\"exec npm publish *\"},{\"allow\":\"file.write notes/**\"}," ++
        "{\"deny\":\"file.write secret/**\"},{\"deny\":\"file.read @project/private/**\"}," ++
        "{\"deny\":\"mcp srv/tool\"}]}";
    const session_deny = "{\"rules\":[{\"deny\":\"file.write notes/x.md\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol, session_deny }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    // Exec: each simple command of `a && b` and of `sh -c`; the rule's why is the text.
    const removed = "Blocked by the project policy: no deletes here (rule \"deny exec rm *\").";
    try expect_routes(&gate, arena, "bash", "{\"command\":\"printf a && rm -f x.txt\"}", removed);
    try expect_routes(&gate, arena, "bash", "{\"command\":\"sh -c 'rm -f x.txt'\"}", removed);
    try expect_routes(&gate, arena, "bash", "{\"command\":\"printf a\"}", "");
    try expect_routes(
        &gate,
        arena,
        "write",
        "{\"path\":\"secret/a.txt\",\"content\":\"x\"}",
        "Blocked by the project policy rule \"deny file.write secret/**\".",
    );
    try expect_routes(
        &gate,
        arena,
        "read",
        "{\"path\":\"private/a.txt\"}",
        "Blocked by the project policy rule \"deny file.read @project/private/**\".",
    );
    try expect_routes(&gate, arena, "read", "{\"path\":\"public/a.txt\"}", "");
    // A rule's ask asks in full mode too; the user's deny names the rule.
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"npm publish --tag next\"}",
        "Blocked: the user did not allow it (the project policy rule \"ask exec npm publish *\").",
    );
    // Ask mode: an allow rule needs no card; another write asks.
    gate.policy.mode = .ask;
    const notes = "{\"path\":\"notes/a.md\",\"content\":\"x\"}";
    try expect_routes(&gate, arena, "write", notes, "");
    try expect_routes(
        &gate,
        arena,
        "write",
        "{\"path\":\"docs/a.md\",\"content\":\"x\"}",
        "Blocked by ymir's ask mode (the user did not allow it).",
    );
    // An allow rule does not widen the read-only mode.
    gate.policy.mode = .read_only;
    try expect_routes(
        &gate,
        arena,
        "write",
        notes,
        "Blocked by ymir's read-only mode (the user did not allow it).",
    );
    // The session's deny over the project's allow: the most local layer decides.
    gate.policy.mode = .ask;
    try expect_routes(
        &gate,
        arena,
        "write",
        "{\"path\":\"notes/x.md\",\"content\":\"x\"}",
        "Blocked by the session policy rule \"deny file.write notes/x.md\".",
    );
    // MCP: the tool is refused before its server is called.
    try expect_routes(
        &gate,
        arena,
        "mcp__srv__tool",
        "{}",
        "Blocked by the project policy rule \"deny mcp srv/tool\".",
    );
    // A subagent with nobody to ask: a deny at once, with the rule and its layer.
    var subagent = try fixture_gate(&.{ null, null, pol }, .subagent, &clock);
    defer subagent.deinit();
    subagent.policy.mode = .full;
    try expect_routes(
        &subagent,
        arena,
        "bash",
        "{\"command\":\"npm publish\"}",
        "Blocked: no user to ask; the policy needs approval for exec npm publish " ++
            "(the project policy rule \"ask exec npm publish *\").",
    );
}

test "policy_layer_closed_and_absent: no key changes nothing; a bad layer denies all, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    var absent = try fixture_gate(&.{}, .main, &clock);
    defer absent.deinit();
    try testing.expect(!absent.layered());
    absent.policy.mode = .full;
    try expect_routes(&absent, arena, "bash", "{\"command\":\"rm -f x\"}", "");
    absent.policy.mode = .ask;
    try expect_routes(
        &absent,
        arena,
        "write",
        "{\"path\":\"a.md\",\"content\":\"x\"}",
        "Blocked by ymir's ask mode (the user did not allow it).",
    );
    absent.policy.mode = .full;
    try expect_routes(&absent, arena, "bash", "{\"command\":\"printf a\"}", "");
    // A form of another tool in the project's policy: the whole layer denies, reads too.
    const claude_form = "{\"rules\":[{\"allow\":\"Bash(printf:*)\"}]}";
    var closed = try fixture_gate(&.{ null, null, claude_form }, .main, &clock);
    defer closed.deinit();
    closed.policy.mode = .full;
    const printed = try same_routes(&closed, arena, "bash", "{\"command\":\"printf a\"}");
    try testing.expect(std.mem.find(u8, printed, "Bash(printf:*)") != null);
    try testing.expect(std.mem.find(u8, printed, "does not parse") != null);
    const read = try same_routes(&closed, arena, "read", "{\"path\":\"a.md\"}");
    try testing.expect(std.mem.find(u8, read, "does not parse") != null);
}

test "policy_closed: a layer that does not parse denies every kind of action, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    var gate = try fixture_gate(&.{ null, null, "{not JSON" }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    const calls = [_][2][]const u8{
        .{ "bash", "{\"command\":\"ls\"}" },
        .{ "read", "{\"path\":\"/a/b\"}" },
        .{ "write", "{\"path\":\"/x\",\"content\":\"\"}" },
        .{ "mcp__srv__tool", "{}" },
    };
    for (calls) |call| {
        const text = try same_routes(&gate, arena, call[0], call[1]);
        try testing.expect(std.mem.startsWith(u8, text, "Blocked by the project policy"));
        try testing.expect(std.mem.find(u8, text, "the policy does not parse, so it denies " ++
            "every action (project : not JSON)") != null);
    }
}

test "policy_floor: a session allow does not open a hard lock, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const allow_all = "{\"rules\":[{\"allow\":\"file.write **\"}]}";
    var gate = try fixture_gate(&.{ null, null, null, allow_all }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    const text = try same_routes(
        &gate,
        arena,
        "write",
        "{\"path\":\".ymir/settings.json\",\"content\":\"{}\"}",
    );
    try testing.expect(std.mem.startsWith(u8, text, "Blocked by a hard lock: "));
}

test "policy_shared_file: the shared file's deny beats the local allow, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const shared = "{\"rules\":[{\"deny\":\"exec git push *\"}]}";
    const local = "{\"rules\":[{\"allow\":\"exec git *\"}]}";
    var gate = try fixture_gate(&.{ null, shared, local }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"git push origin\"}",
        "Blocked by the project_shared policy rule \"deny exec git push *\".",
    );
}

test "policy_chain_refusal: a chain names each denied and asked action once, both routes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"exec git push *\"},{\"deny\":\"exec sh publish.sh *\"}," ++
        "{\"ask\":\"exec npm publish *\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    gate.policy.mode = .full;
    const push = "Blocked by the project policy rule \"deny exec git push *\".";
    const publish = "Blocked by the project policy rule \"deny exec sh publish.sh *\".";
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"git push origin main && sh publish.sh\"}",
        // The longer pattern first, as one layer orders its rules.
        publish ++ " " ++ push,
    );
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"git push origin main && printf ok\"}",
        push,
    );
    try expect_routes(
        &gate,
        arena,
        "bash",
        "{\"command\":\"git push origin && npm publish\"}",
        push ++ " The project policy also asks before exec npm publish " ++
            "(rule \"ask exec npm publish *\").",
    );
}

test "policy_prerun: literal denies refuse the script; an ask does not, in a subagent too" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"exec npm publish *\"},{\"ask\":\"exec npm pack *\"}," ++
        "{\"deny\":\"spawn * model=*opus*\"}]}";
    const publish: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"npm publish\"}",
        .line = 1,
    };
    const start: prerun_module.LiteralCall = .{
        .name = "subagent",
        .native = false,
        .args = "{\"role\":\"subagent\",\"task\":\"x\",\"model\":\"p/opus-4\",\"worktree\":false}",
        .line = 2,
    };
    const pack: prerun_module.LiteralCall = .{
        .name = "bash",
        .native = true,
        .args = "{\"command\":\"npm pack\"}",
        .line = 3,
    };
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    const two = try gate.prerun(arena, &.{ publish, start }, "script-1");
    try testing.expect(std.mem.startsWith(
        u8,
        two,
        prerun_module.REFUSED ++ " its 2 refused calls: " ++
            "run{...} (npm publish), subagent{...}.",
    ));
    try testing.expect(std.mem.find(u8, two, "\"deny exec npm publish *\"") != null);
    try testing.expect(std.mem.find(u8, two, "\"deny spawn * model=*opus*\"") != null);
    const one = try gate.prerun(arena, &.{start}, "script-2");
    const one_text = prerun_module.REFUSED ++ " its subagent{...} call.";
    try testing.expect(std.mem.startsWith(u8, one, one_text));
    // Seven refused calls: five are shown, the rule is named once.
    const seven_calls: [7]prerun_module.LiteralCall = @splat(publish);
    const seven = try gate.prerun(arena, &seven_calls, "script-3");
    try testing.expect(std.mem.find(u8, seven, "its 7 refused calls:") != null);
    try testing.expect(std.mem.find(u8, seven, " and 2 more.") != null);
    try testing.expectEqual(1, std.mem.count(u8, seven, "exec npm publish *"));
    // An ask waits for its answer when the call runs, in the main session and in a subagent.
    try testing.expectEqualStrings("", try gate.prerun(arena, &.{pack}, "script-4"));
    var subagent = try fixture_gate(&.{ null, null, pol }, .subagent, &clock);
    defer subagent.deinit();
    try testing.expectEqualStrings("", try subagent.prerun(arena, &.{pack}, "script-5"));
}

test "policy_prerun: a helper call is checked by the helper it is, whatever its action" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"plan step\"},{\"deny\":\"signal yw_a\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    const Pair = struct { name: []const u8, plain: []const u8, with_action: []const u8 };
    const pairs = [_]Pair{
        .{
            .name = "plan",
            .plain = "{\"step\":2}",
            .with_action = "{\"action\":\"show\",\"step\":2}",
        },
        .{
            .name = "subagent_cancel",
            .plain = "{\"id\":\"yw_a\"}",
            .with_action = "{\"action\":\"status\",\"id\":\"yw_a\"}",
        },
    };
    for (pairs) |pair| {
        const plain = try gate.prerun(arena, &.{.{
            .name = pair.name,
            .native = false,
            .args = pair.plain,
            .line = 1,
        }}, "script-1");
        const with_action = try gate.prerun(arena, &.{.{
            .name = pair.name,
            .native = false,
            .args = pair.with_action,
            .line = 1,
        }}, "script-2");
        const head = try std.mem.concat(arena, u8, &.{
            prerun_module.REFUSED,
            " its ",
            pair.name,
            "{...} call.",
        });
        try testing.expect(std.mem.startsWith(u8, plain, head));
        try testing.expectEqualStrings(plain, with_action);
    }
}

test "policy gate: mode ask omits rule line; what picks command, path, or arguments" {
    var clock: FakeClock = .{ .wall = 5 };
    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = "/p", .project = "/p" });
    policy.mode = .ask;
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    const asked = gate.agent_gate().check(.{
        .id = "c1",
        .name = "write",
        .args = "{\"path\":\"out.txt\",\"content\":\"x\"}",
    });
    try testing.expectEqualStrings("write", asked.ask.tool);
    try testing.expectEqualStrings("out.txt", asked.ask.what);
    try testing.expectEqualStrings("", asked.ask.policy);
    try testing.expectEqualStrings(
        "Blocked by ymir's ask mode (the user did not allow it).",
        asked.ask.refused,
    );
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("ls", try what_of(arena, "{\"path\":\"a\",\"command\":\"ls\"}"));
    try testing.expectEqualStrings("a", try what_of(arena, "{\"command\":\"\",\"path\":\"a\"}"));
    try testing.expectEqualStrings("{\"query\":\"q\"}", try what_of(arena, "{\"query\":\"q\"}"));
    try testing.expectEqualStrings("not json", try what_of(arena, "not json"));
}

test "policy gate: a subagent's ask is a deny" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\",\"why\":\"the parent merges\"}]}"},
        .{ .workspace = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .subagent, clock.clock());
    defer gate.deinit();
    const result = gate.agent_gate().check(.{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"git push\"}",
    });
    try testing.expect(std.mem.startsWith(
        u8,
        result.deny,
        "Blocked: no user to ask; the policy needs approval for exec git push " ++
            "(the global policy rule \"ask exec git push *\").",
    ));
}

// reference: src/agent_core/policy_ask_test.odin:100 (its no-user and timeout cases).
test "policy gate: a subagent's ask goes up its chain; no user, or no answer in time, is a deny" {
    const db_module = @import("../subagent/db.zig");
    var clock: FakeClock = .{ .wall = 5 };
    var t = try db_module.TestDb.init();
    defer t.deinit();
    try db_module.run_put(
        t.db,
        testing.allocator,
        &.{ .id = "yw_b", .parent = "sup:s1", .state = .running },
        "s1",
        null,
    );
    var policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\",\"why\":\"the parent merges\"}]}"},
        .{ .workspace = "/p" },
    );
    policy.ask_timeout_ms = 0;
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .subagent, clock.clock());
    defer gate.deinit();
    gate.run = "yw_b";
    gate.asker = .{ .db = t.db };
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    // The top session has no process: unattended at once (the default), no row.
    const alone = gate.agent_gate().check(.{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"git push\"}",
    });
    try testing.expectEqualStrings(
        "Blocked: no user to ask; the policy needs approval for exec git push " ++
            "(the global policy rule \"ask exec git push *\").",
        alone.deny,
    );
    // It listens: the row goes up; nobody answers in time, a deny.
    try db_module.bell_put(t.db, 40001, "sup:s1", 1);
    const late = gate.agent_gate().check(.{
        .id = "c2",
        .name = "bash",
        .args = "{\"command\":\"git push\"}",
    });
    try testing.expectEqualStrings(
        "Blocked: nobody answered the approval in time, so the ask is a deny " ++
            "(the global policy rule \"ask exec git push *\").",
        late.deny,
    );
    var rows = try t.db.prepare("SELECT origin, holder, answer FROM approval");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("yw_b", rows.column_text(0));
    try testing.expectEqualStrings("sup:s1", rows.column_text(1));
    try testing.expectEqualStrings("timeout", rows.column_text(2));
    try testing.expect(!try rows.step());
    // Each ask's audit row is an ask with the chain's answer.
    var statement = try db.prepare(
        "SELECT decision, answer, answered_by FROM policy_event ORDER BY rowid",
    );
    defer statement.finalize();
    for ([_][]const u8{ "unattended", "timeout" }) |expected| {
        try testing.expect(try statement.step());
        try testing.expectEqualStrings("ask", statement.column_text(0));
        try testing.expectEqualStrings(expected, statement.column_text(1));
        try testing.expectEqualStrings("policy", statement.column_text(2));
    }
    try testing.expect(!try statement.step());
}

// reference: src/agent_core/policy_ask_test.odin:100 (its tail, lines 143-152: the subagent
// "lonely" whose top session has no process; then `"unattended":"wait"` with a 0.1 s
// `ask_timeout_s`).
test "policy_subagent_approval: no client is a deny at once; unattended wait times out" {
    const db_module = @import("../subagent/db.zig");
    const SystemClock = @import("../clock.zig").SystemClock;
    var clock: SystemClock = .init(testing.io);
    var t = try db_module.TestDb.init();
    defer t.deinit();
    try db_module.run_put(
        t.db,
        testing.allocator,
        &.{ .id = "lonely", .parent = "sup:gone", .state = .running },
        "gone",
        null,
    );
    const project = "{\"rules\":[{\"allow\":\"exec make *\"},{\"ask\":\"exec npm publish *\"}," ++
        "{\"deny\":\"exec npm pack *\",\"why\":\"no tarballs\"}]}";
    const chain = "{\"rules\":[{\"ask\":\"exec make *\"}]}";
    const policy = try Policy.load(
        testing.allocator,
        &.{ null, null, project, null, chain },
        .{ .workspace = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .subagent, clock.clock());
    defer gate.deinit();
    gate.run = "lonely";
    gate.asker = .{ .db = t.db };
    const call: agent_module.ToolCall = .{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"make all\"}",
    };
    // nobody to ask (the top session's process is gone): a deny at once
    const alone = gate.agent_gate().check(call);
    try testing.expect(std.mem.find(
        u8,
        alone.deny,
        "no user to ask; the policy needs approval for exec make all",
    ) != null);
    // unattended wait: up to ask_timeout_s, then a deny
    const wait = "{\"unattended\":\"wait\",\"ask_timeout_s\":0.1," ++
        "\"rules\":[{\"allow\":\"exec make *\"}]}";
    gate.policy.deinit();
    gate.policy = try Policy.load(
        testing.allocator,
        &.{ null, null, wait, null, chain },
        .{ .workspace = "/p" },
    );
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const late = gate.agent_gate().check(call);
    const spent_ms = start.untilNow(testing.io, .awake).toMilliseconds();
    try testing.expect(std.mem.find(u8, late.deny, "nobody answered") != null);
    try testing.expect(spent_ms >= 100);
    try testing.expect(spent_ms < 5_000);
}

test "policy_refusal_coord: spawn, signal, msg and plan rules refuse coordination calls" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"spawn * model=*opus*\",\"why\":\"subagents run on " ++
        "cheaper models here\"},{\"deny\":\"signal yw_keep\"},{\"deny\":\"msg *\"}," ++
        "{\"deny\":\"plan decide\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    const opus = "Blocked by the project policy: subagents run on cheaper models here " ++
        "(rule \"deny spawn * model=*opus*\").";
    const Case = struct { tool: []const u8, args: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{
            .tool = "subagent",
            .args = "{\"role\":\"subagent\",\"task\":\"x\",\"model\":\"p/claude-opus-4\"," ++
                "\"worktree\":false}",
            .text = opus,
        },
        .{
            .tool = "subagent",
            .args = "{\"role\":\"subagent\",\"task\":\"x\",\"model\":\"p/claude-sonnet-4\"," ++
                "\"worktree\":false}",
            .text = "",
        },
        .{
            .tool = "subagent",
            .args = "{\"role\":\"subagent\",\"task\":\"x\"," ++
                "\"model\":\"p/opus\",\"worktree\":false}",
            .text = opus,
        },
        .{
            .tool = "agent",
            .args = "{\"action\":\"oracle\",\"question\":\"q\",\"model\":\"p/opus\"}",
            .text = opus,
        },
        .{
            .tool = "subagent_cancel",
            .args = "{\"id\":\"yw_keep\"}",
            .text = "Blocked by the project policy rule \"deny signal yw_keep\".",
        },
        .{ .tool = "subagent_cancel", .args = "{\"id\":\"yw_other\"}", .text = "" },
        .{
            .tool = "msg",
            .args = "{\"action\":\"send\",\"to\":\"orchestrator\",\"text\":\"x\"}",
            .text = "Blocked by the project policy rule \"deny msg *\".",
        },
        .{
            .tool = "plan",
            .args = "{\"action\":\"decide\",\"what\":\"x\"}",
            .text = "Blocked by the project policy rule \"deny plan decide\".",
        },
        .{
            .tool = "plan",
            .args = "{\"action\":\"step\",\"step\":1,\"state\":\"active\"}",
            .text = "",
        },
    };
    for (cases) |case| try expect_routes(&gate, arena, case.tool, case.args, case.text);
}

/// The caller's model and one ended child run in a worktree, for the coordination actions.
const CallerRuns = struct {
    fn runs() check_module.Runs {
        return .{ .vtable = &VTABLE };
    }

    const VTABLE: check_module.Runs.VTable = .{
        .caller_model = caller_model,
        .worktree_default = worktree_default,
        .run = run,
    };

    fn caller_model(_: ?*anyopaque, _: std.mem.Allocator) check_module.Error![]const u8 {
        return "p/claude-opus-4";
    }

    fn worktree_default(_: ?*anyopaque, _: std.mem.Allocator) check_module.Error!bool {
        return false;
    }

    fn run(
        _: ?*anyopaque,
        _: std.mem.Allocator,
        name: []const u8,
    ) check_module.Error!?check_module.RunFacts {
        if (!std.mem.eql(u8, name, "yw_r")) return null;
        return .{
            .id = "yw_r",
            .role = .subagent,
            .model = "p/sonnet",
            .worktree = true,
            .state = .done,
            .child = true,
        };
    }
};

test "policy_refusal_coord: a deny rule refuses each coordination action the call makes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    const pol = "{\"rules\":[{\"deny\":\"spawn * model=* worktree=yes\"}," ++
        "{\"deny\":\"spawn reviewer *\"},{\"deny\":\"spawn * model=*opus*\"}," ++
        "{\"deny\":\"msg yw_b\"},{\"deny\":\"exec git log\"}," ++
        "{\"deny\":\"plan close\"},{\"deny\":\"plan review\"}]}";
    var gate = try fixture_gate(&.{ null, null, pol }, .main, &clock);
    defer gate.deinit();
    gate.runs = CallerRuns.runs();
    const blocked = "Blocked by the project policy rule ";
    const Case = struct { tool: []const u8, args: []const u8, text: []const u8 };
    const cases = [_]Case{
        // A boolean worktree.
        .{
            .tool = "subagent",
            .args = "{\"role\":\"subagent\",\"task\":\"x\",\"model\":\"p/s\",\"worktree\":true}",
            .text = blocked ++ "\"deny spawn * model=* worktree=yes\".",
        },
        // No model: the caller's.
        .{
            .tool = "subagent",
            .args = "{\"role\":\"subagent\",\"task\":\"x\",\"worktree\":false}",
            .text = blocked ++ "\"deny spawn * model=*opus*\".",
        },
        // A resume: the run's own model and worktree.
        .{
            .tool = "subagent_handoff",
            .args = "{\"id\":\"yw_r\",\"restart\":true,\"text\":\"go\"}",
            .text = blocked ++ "\"deny spawn * model=* worktree=yes\".",
        },
        // A msg that wakes an ended child resumes it.
        .{
            .tool = "msg",
            .args = "{\"to\":\"yw_r\",\"text\":\"go on\"}",
            .text = blocked ++ "\"deny spawn * model=* worktree=yes\".",
        },
        // The role of the start.
        .{
            .tool = "subagent",
            .args = "{\"role\":\"reviewer\",\"task\":\"x\"," ++
                "\"model\":\"p/s\"," ++
                "\"worktree\":false}",
            .text = blocked ++ "\"deny spawn reviewer *\".",
        },
        // Each recipient of a list.
        .{
            .tool = "msg",
            .args = "{\"action\":\"call\",\"to\":[\"yw_a\",\"yw_b\"],\"text\":\"x\"}",
            .text = blocked ++ "\"deny msg yw_b\".",
        },
        .{
            .tool = "msg",
            .args = "{\"action\":\"call\",\"to\":[\"yw_a\"],\"text\":\"x\"}",
            .text = "",
        },
        // The git sub-command that git_state runs.
        .{
            .tool = "git_state",
            .args = "{\"log\":5}",
            .text = blocked ++ "\"deny exec git log\".",
        },
        // The plan verbs of a step's state and an entry's kind.
        .{
            .tool = "plan",
            .args = "{\"action\":\"step\",\"step\":1,\"state\":\"done\"}",
            .text = blocked ++ "\"deny plan close\".",
        },
        .{
            .tool = "plan",
            .args = "{\"action\":\"entry\",\"kind\":\"review\",\"text\":\"ok\"}",
            .text = blocked ++ "\"deny plan review\".",
        },
    };
    for (cases) |case| {
        expect_routes(&gate, arena, case.tool, case.args, case.text) catch |err| {
            std.debug.print("{s} {s}\n", .{ case.tool, case.args });
            return err;
        };
    }
}

test "policy_approval_batch: a subagent's batch posts all its asks before it waits for any" {
    const db_module = @import("../subagent/db.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 5 };
    var t = try db_module.TestDb.init();
    defer t.deinit();
    // The tree: the top session listens; mid is its subagent; builder and sib are mid's.
    for ([_][2][]const u8{
        .{ "mid", "sup:top" },
        .{ "builder", "mid" },
        .{ "sib", "mid" },
    }) |pair| try db_module.run_put(
        t.db,
        testing.allocator,
        &.{ .id = pair[0], .parent = pair[1], .state = .running },
        "top",
        null,
    );
    try db_module.bell_put(t.db, 40001, "sup:top", 1);
    const project = "{\"rules\":[{\"allow\":\"exec make *\"},{\"ask\":\"exec npm publish *\"}," ++
        "{\"deny\":\"exec npm pack *\",\"why\":\"no tarballs\"}]}";
    const chain = "{\"rules\":[{\"ask\":\"exec make *\"},{\"ask\":\"exec npm *\"}]}";
    var builder = try fixture_gate(&.{ null, null, project, null, chain }, .subagent, &clock);
    defer builder.deinit();
    builder.run = "builder";
    builder.asker = .{ .db = t.db };
    var mid = try fixture_gate(&.{ null, null, project }, .subagent, &clock);
    defer mid.deinit();
    mid.run = "mid";
    // Both gates return without a wait: each ask is posted.
    const seam = builder.agent_gate();
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const make_a = "{\"command\":\"make a\"}";
    const make_b = "{\"command\":\"make b\"}";
    const first = seam.post(arena, .{ .id = "c1", .name = "bash", .args = make_a });
    const second = seam.post(arena, .{ .id = "c2", .name = "bash", .args = make_b });
    try testing.expect(start.untilNow(testing.io, .awake).toMilliseconds() < 1_000);
    try testing.expect(first == .pending);
    try testing.expect(second == .pending);
    // Both rows are open and held by mid before any wait.
    var rows = try t.db.prepare("SELECT id, origin, holder FROM approval ORDER BY id");
    defer rows.finalize();
    var ids: [2]i64 = undefined;
    for (&ids) |*id| {
        try testing.expect(try rows.step());
        id.* = rows.column_int(0);
        try testing.expectEqualStrings("builder", rows.column_text(1));
        try testing.expectEqualStrings("mid", rows.column_text(2));
    }
    try testing.expect(!try rows.step());
    try testing.expect(ids[0] != ids[1]);
    // Mid's policy allows make: each ask settles with its answer.
    const for_user = try mid.approval_server().serve_rows(t.db, arena, 6, "mid", "sup:top");
    try testing.expectEqual(0, for_user.len);
    try testing.expect(seam.settle(arena, first.pending) == .allow);
    try testing.expect(seam.settle(arena, second.pending) == .allow);
}

fn stop_later(flag: *std.atomic.Value(bool)) void {
    defer flag.store(true, .release);
    testing.io.sleep(.fromMilliseconds(50), .awake) catch return;
}

// no reference test: git grep -n 'run was stopped' a0301b53d -- 'src/**/*_test.odin'
// (no hit; the stop path is policy_ask.odin:330 approval_wait).
test "policy gate: a stop ends a subagent's open ask at once, as a deny that closes the row" {
    const db_module = @import("../subagent/db.zig");
    var clock: FakeClock = .{ .wall = 5 };
    var t = try db_module.TestDb.init();
    defer t.deinit();
    try db_module.run_put(
        t.db,
        testing.allocator,
        &.{ .id = "yw_b", .parent = "sup:s1", .state = .running },
        "s1",
        null,
    );
    try db_module.bell_put(t.db, 40001, "sup:s1", 1);
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"ask\":\"exec git push *\"}]}"},
        .{ .workspace = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .subagent, clock.clock());
    defer gate.deinit();
    gate.run = "yw_b";
    gate.asker = .{ .db = t.db };
    // The ask waits up to the default timeout (600 s); the stop comes while it is open.
    try testing.expectEqual(layers.ASK_TIMEOUT_MS_DEFAULT, gate.policy.ask_timeout_ms);
    var stop: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, stop_later, .{&stop});
    const start = std.Io.Timestamp.now(testing.io, .awake);
    const result = gate.agent_gate().check(.{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"git push\"}",
        .stop = &stop,
    });
    const spent_ms = start.untilNow(testing.io, .awake).toMilliseconds();
    thread.join();
    try testing.expect(spent_ms < 5_000);
    try testing.expect(std.mem.find(u8, result.deny, "the run was stopped") != null);
    var rows = try t.db.prepare("SELECT answer, note FROM approval");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqualStrings("deny", rows.column_text(0));
    try testing.expectEqualStrings("the run was stopped", rows.column_text(1));
    try testing.expect(!try rows.step());
}

test "policy gate: MCP tools allow, ask and deny by server and tool, each refusal audited" {
    var clock: FakeClock = .{ .wall = 5 };
    const policy = try Policy.load(
        testing.allocator,
        &.{"{\"rules\":[{\"allow\":\"mcp notes/*\"},{\"ask\":\"mcp files/write\"}," ++
            "{\"deny\":\"mcp web/*\",\"why\":\"no web tools\"}]}"},
        .{ .workspace = "/p", .project = "/p" },
    );
    var gate: PolicyGate = .init(testing.allocator, testing.io, policy, .main, clock.clock());
    defer gate.deinit();
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;
    const seam = gate.agent_gate();
    try testing.expect(seam.check(.{
        .id = "m1",
        .name = "mcp__notes__list",
        .args = "{}",
    }) == .allow);
    const asked = seam.check(.{
        .id = "m2",
        .name = "mcp__files__write",
        .args = "{\"path\":\"a.txt\"}",
    });
    try testing.expectEqualStrings("m2", asked.ask.call_id);
    try testing.expectEqualStrings("mcp__files__write", asked.ask.tool);
    try testing.expectEqualStrings("mcp files/write\x00", asked.ask.asked);
    try testing.expect(asked.ask.audit_id > 0);
    const denied = seam.check(.{
        .id = "m3",
        .name = "mcp__web__fetch",
        .args = "{\"url\":\"https://a\"}",
    });
    try testing.expect(std.mem.find(u8, denied.deny, "no web tools") != null);
    // A name without its server, or arguments that are not an object, never reach a server.
    try testing.expect(seam.check(.{ .id = "m4", .name = "mcp__notes", .args = "{}" }) == .deny);
    try testing.expect(seam.check(.{
        .id = "m5",
        .name = "mcp__notes__list",
        .args = "[1]",
    }) == .deny);
    var statement = try db.prepare("SELECT count(*) FROM policy_event");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqual(@as(i64, 4), statement.column_int(0));
}

/// A gate with plugin tool rules and an audit table: `notes` allowed, `files/write` asked,
/// `web` denied.
const PluginGate = struct {
    clock: FakeClock,
    gate: PolicyGate,
    db: sqlite.Db,

    fn init(fixture: *PluginGate) !void {
        fixture.clock = .{ .wall = 5 };
        const policy = try Policy.load(
            testing.allocator,
            &.{"{\"rules\":[{\"allow\":\"mcp notes/*\"},{\"ask\":\"mcp files/write\"}," ++
                "{\"deny\":\"mcp web/*\",\"why\":\"no web tools\"}]}"},
            .{ .workspace = "/p", .project = "/p" },
        );
        fixture.gate = .init(testing.allocator, testing.io, policy, .main, fixture.clock.clock());
        fixture.db = try sqlite.Db.open(":memory:", .read_write_create);
        for (@import("../store/schema.zig").of(.run_session).objects) |object| {
            if (std.mem.eql(u8, object.name, "policy_event")) try fixture.db.exec(object.sql);
        }
        fixture.gate.db = fixture.db;
    }

    fn deinit(fixture: *PluginGate) void {
        fixture.gate.deinit();
        fixture.db.close();
    }

    fn audit_rows(fixture: *PluginGate) !i64 {
        var statement = try fixture.db.prepare("SELECT count(*) FROM policy_event");
        defer statement.finalize();
        try testing.expect(try statement.step());
        return statement.column_int(0);
    }
};

test "policy gate: a plugin tool allowed by its plugin rule runs" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expect(fixture.gate.agent_gate().check(.{
        .id = "p1",
        .name = "plugin__notes__list",
        .args = "{}",
    }) == .allow);
}

test "policy gate: a plugin tool asked by its rule names the action mcp plugin/tool" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    const asked = fixture.gate.agent_gate().check(.{
        .id = "p2",
        .name = "plugin__files__write",
        .args = "{\"path\":\"a.txt\"}",
    });
    try testing.expectEqualStrings("mcp files/write\x00", asked.ask.asked);
}

test "policy gate: a plugin tool denied by its rule gets the rule's reason" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    const denied = fixture.gate.agent_gate().check(.{
        .id = "p3",
        .name = "plugin__web__fetch",
        .args = "{}",
    });
    try testing.expect(std.mem.find(u8, denied.deny, "no web tools") != null);
}

test "policy gate: a plugin tool refusal writes an audit row" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    _ = fixture.gate.agent_gate().check(.{
        .id = "p4",
        .name = "plugin__web__fetch",
        .args = "{}",
    });
    try testing.expectEqual(@as(i64, 1), try fixture.audit_rows());
}

test "policy gate: a plugin tool name without its tool is denied" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expect(fixture.gate.agent_gate().check(.{
        .id = "p5",
        .name = "plugin__notes",
        .args = "{}",
    }) == .deny);
}

test "policy gate: a plugin tool with arguments that are not an object is denied" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    try testing.expect(fixture.gate.agent_gate().check(.{
        .id = "p6",
        .name = "plugin__notes__list",
        .args = "[1]",
    }) == .deny);
}

test "policy gate: a plugin tool with no rule follows the mode" {
    var fixture: PluginGate = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.gate.policy.mode = .ask;
    try testing.expect(fixture.gate.agent_gate().check(.{
        .id = "p7",
        .name = "plugin__other__run",
        .args = "{}",
    }) == .ask);
}

test "policy gate: check_bound binds parent, writes through allowed leaf link, keeps deny" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work/sub");
    try tmp.dir.createDirPath(io, "denied");
    try tmp.dir.writeFile(io, .{ .sub_path = "work/real.txt", .data = "ok\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "denied/secret.txt", .data = "keep\n" });

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const work_root = try std.fs.path.join(arena, &.{ base, "work" });
    const secret = try std.fs.path.join(arena, &.{ base, "denied/secret.txt" });
    const denied_dir = try std.fs.path.join(arena, &.{ base, "denied" });
    try tmp.dir.symLink(io, secret, "work/to_denied.txt", .{});
    try tmp.dir.symLink(io, "real.txt", "work/to_allowed.txt", .{});
    try tmp.dir.symLink(io, "loop_b", "work/loop_a", .{});
    try tmp.dir.symLink(io, "loop_a", "work/loop_b", .{});

    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = work_root });
    policy.role = .subagent;
    var clock: FakeClock = .{};
    var gate = PolicyGate.init(testing.allocator, io, policy, .subagent, clock.clock());
    defer gate.deinit();

    // 1. Leaf symlink to a denied file is refused by role confinement (no handle returned).
    var denied_bound = gate.agent_gate().check_bound(arena, .{
        .id = "b1",
        .name = "write",
        .args = "{\"path\":\"to_denied.txt\",\"content\":\"x\"}",
    });
    defer denied_bound.deinit(io);
    try testing.expect(denied_bound.result == .deny);
    try testing.expect(denied_bound.write_target == null);
    try testing.expect(std.mem.find(u8, denied_bound.result.deny, "role subagent") != null);

    // 2. Leaf symlink to an allowed file binds to the real target's parent and writes through.
    var link_bound = gate.agent_gate().check_bound(arena, .{
        .id = "b2",
        .name = "write",
        .args = "{\"path\":\"to_allowed.txt\",\"content\":\"updated\"}",
    });
    defer link_bound.deinit(io);
    try testing.expect(link_bound.result == .allow);
    try testing.expect(link_bound.write_target != null);
    try testing.expectEqualStrings("real.txt", link_bound.write_target.?.leaf);
    try link_bound.write_target.?.write_atomic(io, "updated\n");
    const link_st = try tmp.dir.statFile(io, "work/to_allowed.txt", .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.sym_link, link_st.kind);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("updated\n", try tmp.dir.readFile(io, "work/real.txt", &buf));

    // 3. Symlink loop is refused with the unresolved-link hard lock.
    var loop_bound = gate.agent_gate().check_bound(arena, .{
        .id = "b3",
        .name = "write",
        .args = "{\"path\":\"loop_a\",\"content\":\"x\"}",
    });
    defer loop_bound.deinit(io);
    try testing.expect(loop_bound.result == .deny);
    try testing.expect(loop_bound.write_target == null);
    try testing.expect(
        std.mem.find(u8, loop_bound.result.deny, "cannot resolve link target") != null,
    );

    // 4. Normal write binds real parent handle; swapping parent after check keeps write off denied.
    var ok_bound = gate.agent_gate().check_bound(arena, .{
        .id = "b4",
        .name = "write",
        .args = "{\"path\":\"sub/out.txt\",\"content\":\"ok\"}",
    });
    defer ok_bound.deinit(io);
    try testing.expect(ok_bound.result == .allow);
    try testing.expect(ok_bound.write_target != null);
    try tmp.dir.rename("work/sub", tmp.dir, "work/sub_old", io);
    try tmp.dir.symLink(io, denied_dir, "work/sub", .{ .is_directory = true });
    try ok_bound.write_target.?.write_atomic(io, "ok\n");
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "denied/out.txt", .{}));
    try testing.expectEqualStrings("ok\n", try tmp.dir.readFile(io, "work/sub_old/out.txt", &buf));
}

test "policy gate: role subagent allows own spill folder and denies other spill or outside" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "scratch");
    try tmp.dir.createDirPath(io, "runs/yw_own/out");
    try tmp.dir.createDirPath(io, "ymir-out/yw_own");
    try tmp.dir.createDirPath(io, "ymir-out/yw_other");
    try tmp.dir.createDirPath(io, "outside");

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const work_root = try std.fs.path.join(arena, &.{ base, "work" });
    const scratch_root = try std.fs.path.join(arena, &.{ base, "scratch" });
    const run_out = try std.fs.path.join(arena, &.{ base, "runs/yw_own/out" });
    const own_spill = try std.fs.path.join(arena, &.{ base, "ymir-out/yw_own" });
    const other_spill = try std.fs.path.join(arena, &.{ base, "ymir-out/yw_other" });
    const spill_root = try std.fs.path.join(arena, &.{ base, "ymir-out" });
    const outside_dir = try std.fs.path.join(arena, &.{ base, "outside" });

    var policy = try Policy.load(testing.allocator, &.{}, .{
        .workspace = work_root,
        .scratch = scratch_root,
        .run_dir = run_out,
        .spill = own_spill,
    });
    policy.role = .subagent;
    var clock: FakeClock = .{};
    var gate = PolicyGate.init(testing.allocator, io, policy, .subagent, clock.clock());
    defer gate.deinit();

    // 1. Write and bash redirect into the subagent's own session spill folder are allowed.
    const own_file = try std.fs.path.join(arena, &.{ own_spill, "tests-1.txt" });
    const write_own = try std.json.Stringify.valueAlloc(
        arena,
        .{ .path = own_file, .content = "ok" },
        .{},
    );
    var own_bound = gate.agent_gate().check_bound(arena, .{
        .id = "sp1",
        .name = "write",
        .args = write_own,
    });
    defer own_bound.deinit(io);
    try testing.expect(own_bound.result == .allow);

    const bash_own = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = try std.fmt.allocPrint(arena, "echo ok > '{s}'", .{own_file}) },
        .{},
    );
    try testing.expect(gate.agent_gate().check(.{
        .id = "sp2",
        .name = "bash",
        .args = bash_own,
    }) == .allow);

    // 2. Another session's spill folder, the shared spill root, and outside paths are denied.
    const denied_paths = [_][]const u8{
        try std.fs.path.join(arena, &.{ other_spill, "tests-1.txt" }),
        try std.fs.path.join(arena, &.{ spill_root, "loose.txt" }),
        try std.fs.path.join(arena, &.{ outside_dir, "escape.txt" }),
    };
    for (denied_paths) |target| {
        const write_denied = try std.json.Stringify.valueAlloc(
            arena,
            .{ .path = target, .content = "no" },
            .{},
        );
        const write_res = gate.agent_gate().check(.{
            .id = "sp_w",
            .name = "write",
            .args = write_denied,
        });
        try testing.expect(write_res == .deny);
        try testing.expect(std.mem.find(u8, write_res.deny, "role subagent") != null);

        const bash_denied = try std.json.Stringify.valueAlloc(
            arena,
            .{ .command = try std.fmt.allocPrint(arena, "echo no > '{s}'", .{target}) },
            .{},
        );
        const bash_res = gate.agent_gate().check(.{
            .id = "sp_b",
            .name = "bash",
            .args = bash_denied,
        });
        try testing.expect(bash_res == .deny);
        try testing.expect(std.mem.find(u8, bash_res.deny, "role subagent") != null);
    }
}
test "policy gate: default-off hot path bypasses evaluation in O(1); decoupled from sandbox" {
    const gpa = testing.allocator;
    const io = testing.io;
    const Level = @import("../sandbox/level.zig").Level;
    var clock: FakeClock = .{ .wall = 100 };
    const roots: Roots = .{ .workspace = "/repo", .project = "/repo", .home = "/home/u" };

    // 1. Default stack: both policy_enabled and sandbox are OFF.
    const empty = settings_layers.empty_stack();
    try testing.expectEqual(
        settings_layers.PolicySwitch.off,
        try settings_layers.policy_enabled_of(gpa, &empty),
    );
    try testing.expectEqual(Level.off, try settings_layers.sandbox_os_level_of(gpa, &empty));

    // Even when restrictive policy rules are present, policy_enabled=off bypasses evaluation.
    var off_stack = settings_layers.empty_stack();
    off_stack.set(.session, .{ .members = &.{
        .{ .key = "policy", .value = "{\"deny_cmds\":[\"rm *\"],\"deny_dirs\":[\"secrets\"]}" },
    } });
    const off_policy = try load_settings(gpa, &off_stack, roots, null, .main, null);
    var gate = PolicyGate.init(gpa, io, off_policy, .main, clock.clock());
    defer gate.deinit();
    gate.roots = roots;
    try testing.expect(!gate.is_enabled());
    try testing.expect(gate.agent_gate().check(.{
        .id = "c1",
        .name = "bash",
        .args = "{\"command\":\"rm -rf /repo/secrets/key\"}",
    }) == .allow);
    try testing.expect(gate.agent_gate().check_bound(gpa, .{
        .id = "c2",
        .name = "write",
        .args = "{\"path\":\"/repo/secrets/key\",\"content\":\"x\"}",
    }).result == .allow);
    try testing.expect(try gate.allows_read(gpa, "/repo/secrets/key"));
    try testing.expectEqualStrings("", try gate.scout_read_refusal(gpa, "/repo/secrets/key"));
    try testing.expect(!gate.layered());

    // 2. policy=off, sandbox=on -> policy still bypassed, OS sandbox level is standard.
    var sandbox_only = settings_layers.empty_stack();
    sandbox_only.set(.session, .{ .members = &.{
        .{ .key = "sandbox", .value = "\"on\"" },
        .{ .key = "policy", .value = "{\"deny_cmds\":[\"rm *\"]}" },
    } });
    try gate.swap_settings(&sandbox_only, false);
    try testing.expect(!gate.is_enabled());
    try testing.expectEqual(
        Level.standard,
        try settings_layers.sandbox_os_level_of(gpa, &sandbox_only),
    );
    try testing.expect(gate.agent_gate().check(.{
        .id = "c3",
        .name = "bash",
        .args = "{\"command\":\"rm -rf foo\"}",
    }) == .allow);

    // 3. policy=on, sandbox=off -> policy enforced, OS sandbox off.
    var policy_only = settings_layers.empty_stack();
    policy_only.set(.session, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "policy_default", .value = "\"deny\"" },
        .{
            .key = "policy",
            .value = "{\"allow_dirs\":[\"src\"],\"deny_dirs\":[\"src/secret\"]," ++
                "\"allow_cmds\":[\"zig *\"],\"deny_cmds\":[\"rm *\"]," ++
                "\"allow_net\":[\"api.github.com\"]}",
        },
    } });
    try gate.swap_settings(&policy_only, false);
    try testing.expect(gate.is_enabled());
    try testing.expectEqual(
        Level.off,
        try settings_layers.sandbox_os_level_of(gpa, &policy_only),
    );

    // Allowed cmd passes; denied cmd and unmatched cmd (policy_default=deny) are denied.
    try testing.expect(gate.agent_gate().check(.{
        .id = "c4",
        .name = "bash",
        .args = "{\"command\":\"zig build check\"}",
    }) == .allow);
    try testing.expect(gate.agent_gate().check(.{
        .id = "c5",
        .name = "bash",
        .args = "{\"command\":\"rm -rf foo\"}",
    }) == .deny);
    try testing.expect(gate.agent_gate().check(.{
        .id = "c6",
        .name = "bash",
        .args = "{\"command\":\"curl https://example.com\"}",
    }) == .deny);
    // Allowed dir vs denied subdir vs unmatched dir under policy_default=deny.
    try testing.expect(gate.agent_gate().check(.{
        .id = "c7",
        .name = "read",
        .args = "{\"path\":\"/repo/src/main.zig\"}",
    }) == .allow);
    try testing.expect(gate.agent_gate().check(.{
        .id = "c8",
        .name = "read",
        .args = "{\"path\":\"/repo/src/secret/key.pem\"}",
    }) == .deny);
    try testing.expect(gate.agent_gate().check(.{
        .id = "c9",
        .name = "read",
        .args = "{\"path\":\"/repo/other/file.txt\"}",
    }) == .deny);

    // 4. policy=on, policy_default=ask, sandbox=on -> unmatched asks, both active independently.
    var both_on = settings_layers.empty_stack();
    both_on.set(.session, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "policy_default", .value = "\"ask\"" },
        .{ .key = "sandbox", .value = "\"on\"" },
        .{
            .key = "policy",
            .value = "{\"allow_cmds\":[\"zig *\"],\"rules\":[{\"deny\":\"exec rm *\"}]}",
        },
    } });
    try gate.swap_settings(&both_on, false);
    try testing.expect(gate.is_enabled());
    try testing.expectEqual(
        Level.standard,
        try settings_layers.sandbox_os_level_of(gpa, &both_on),
    );
    try testing.expect(gate.agent_gate().check(.{
        .id = "c10",
        .name = "bash",
        .args = "{\"command\":\"zig test\"}",
    }) == .allow);
    try testing.expect(gate.agent_gate().check(.{
        .id = "c11",
        .name = "bash",
        .args = "{\"command\":\"rm -rf foo\"}",
    }) == .deny);
    try testing.expect(gate.agent_gate().check(.{
        .id = "c12",
        .name = "bash",
        .args = "{\"command\":\"echo hello\"}",
    }) == .ask);
}
test "policy capability: deny_caps parsing, wildcard inference, and subagent_chain" {
    const gpa = testing.allocator;
    const roots: layers.Roots = .{ .workspace = "/repo" };
    // 1. Valid deny_caps parse and expose disabled capabilities when enabled.
    var valid = try Policy.load(gpa, &.{
        "{\"deny_caps\":[\"http\",\"git\"]}",
    }, roots);
    defer valid.deinit();
    try testing.expectEqual(@as(usize, 0), valid.errors.len);
    try testing.expect(valid.closed.count() == 0);
    valid.enabled = .on;
    const valid_caps = valid.disabled_capabilities(false);
    try testing.expect(valid_caps.contains(.http));
    try testing.expect(valid_caps.contains(.git));
    try testing.expect(!valid_caps.contains(.shell));
    try testing.expect(!valid_caps.contains(.write));
    try testing.expect(!valid_caps.contains(.subagent));
    try testing.expect(!valid_caps.contains(.mcp));

    // When policy is OFF and sandbox_net_off is false -> always empty (0 cache/prompt impact).
    valid.enabled = .off;
    try testing.expectEqual(@as(usize, 0), valid.disabled_capabilities(false).count());
    // When sandbox_net_off is true even with policy OFF -> disables .http only.
    const sb_net_off = valid.disabled_capabilities(true);
    try testing.expect(sb_net_off.contains(.http));
    try testing.expectEqual(@as(usize, 1), sb_net_off.count());

    // 2. Unknown capability name is cleanly rejected as a layer parse error (closes layer).
    var unknown = try Policy.load(gpa, &.{
        "{\"deny_caps\":[\"http\",\"telepathy\"]}",
    }, roots);
    defer unknown.deinit();
    try testing.expect(unknown.closed.contains(.global));
    try testing.expectEqual(@as(usize, 1), unknown.errors.len);
    try testing.expect(std.mem.find(u8, unknown.errors[0], "unknown capability") != null);
    try testing.expect(std.mem.find(u8, unknown.errors[0], "telepathy") != null);

    // 3. Wildcard `*` / `**` inference across all 6 capabilities.
    var wild = try Policy.load(gpa, &.{
        "{\"deny_net\":[\"*\"],\"deny_cmds\":[\"*\"]," ++
            "\"rules\":[" ++
            "{\"deny\":\"git *\"}," ++
            "{\"deny\":\"spawn *\"}," ++
            "{\"deny\":\"mcp *\"}," ++
            "{\"deny\":\"file.write **\"}" ++
            "]}",
    }, roots);
    defer wild.deinit();
    wild.enabled = .on;
    const wild_caps = wild.disabled_capabilities(false);
    for (std.enums.values(layers.Capability)) |cap| {
        try testing.expect(wild_caps.contains(cap));
    }

    // `file.write *` also infers `.write`.
    var wild_star = try Policy.load(gpa, &.{
        "{\"rules\":[{\"deny\":\"file.write *\"}]}",
    }, roots);
    defer wild_star.deinit();
    wild_star.enabled = .on;
    try testing.expect(wild_star.disabled_capabilities(false).contains(.write));

    // 4. More local user-owned allow rule overrides global wildcard deny; narrow layer does not.
    var overridden = try Policy.load(gpa, &.{
        "{\"deny_net\":[\"*\"]}", // global
        null, // project_shared
        null, // project_local
        "{\"allow_net\":[\"api.github.com\"]}", // session
    }, roots);
    defer overridden.deinit();
    overridden.enabled = .on;
    try testing.expect(!overridden.disabled_capabilities(false).contains(.http));

    var narrow_wild = try Policy.load(gpa, &.{
        null, // global
        "{\"deny_net\":[\"*\"]}", // project_shared (narrow)
        null, // project_local
        "{\"allow_net\":[\"api.github.com\"]}", // session
    }, roots);
    defer narrow_wild.deinit();
    narrow_wild.enabled = .on;
    try testing.expect(narrow_wild.disabled_capabilities(false).contains(.http));

    // 5. subagent_chain propagates deny_caps to child policy JSON.
    valid.enabled = .on;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var diag: layers.ChainDiagnostics = .{};
    const chain_json = try layers.subagent_chain(arena_state.allocator(), &valid, "", &diag);
    try testing.expect(std.mem.find(u8, chain_json, "\"deny_caps\"") != null);
    try testing.expect(std.mem.find(u8, chain_json, "\"http\"") != null);
    try testing.expect(std.mem.find(u8, chain_json, "\"git\"") != null);
}

test "policy capability: PolicyGate enforces deny_caps across action.Kind with O(1) OFF bypass" {
    const gpa = testing.allocator;
    const io = testing.io;
    const roots: layers.Roots = .{ .workspace = "/repo" };
    var base = try Policy.load(gpa, &.{}, roots);
    base.enabled = .off;
    var clock: FakeClock = .{ .wall = 100 };
    var gate = PolicyGate.init(gpa, io, base, .main, clock.clock());
    defer gate.deinit();
    gate.roots = roots;
    var stack = settings_layers.empty_stack();
    stack.set(.session, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "mode", .value = "\"auto\"" },
        .{
            .key = "policy",
            .value = "{\"deny_caps\":[\"git\",\"http\",\"shell\",\"write\",\"subagent\",\"mcp\"]}",
        },
    } });
    try gate.swap_settings(&stack, false);
    try testing.expect(gate.is_enabled());
    const disabled = gate.disabled_capabilities(false);
    for (std.enums.values(layers.Capability)) |cap| {
        try testing.expect(disabled.contains(cap));
    }

    // git capability blocks `bash` running git, read-only `git_op`, `git`, and `git_state`
    // via `deny_caps git` (not argument validation).
    var git_only_stack = settings_layers.empty_stack();
    git_only_stack.set(.session, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "mode", .value = "\"auto\"" },
        .{ .key = "policy", .value = "{\"deny_caps\":[\"git\"]}" },
    } });
    try gate.swap_settings(&git_only_stack, false);
    const git_cases = [_]struct {
        id: []const u8,
        name: []const u8,
        args: []const u8,
    }{
        .{ .id = "cap-git-bash", .name = "bash", .args = "{\"command\":\"git status\"}" },
        .{ .id = "cap-git-op", .name = "git_op", .args = "{\"verb\":\"status\"}" },
        .{ .id = "cap-git", .name = "git", .args = "{}" },
        .{ .id = "cap-git-state", .name = "git_state", .args = "{\"audit\":true}" },
    };
    for (git_cases) |tc| {
        const res = gate.agent_gate().check(.{ .id = tc.id, .name = tc.name, .args = tc.args });
        switch (res) {
            .deny => |msg| {
                try testing.expect(std.mem.find(u8, msg, "deny_caps git") != null);
                try testing.expect(std.mem.find(u8, msg, "arguments") == null);
            },
            .allow, .ask => return error.TestExpectedDeny,
        }
    }
    // Non-git bash still allowed when only git is denied.
    try testing.expect(gate.agent_gate().check(.{
        .id = "cap-non-git-bash",
        .name = "bash",
        .args = "{\"command\":\"echo hi\"}",
    }) == .allow);
    // All 6 capabilities enforced across their action kinds.
    try gate.swap_settings(&stack, false);
    try testing.expect(gate.agent_gate().check(.{
        .id = "cap-http",
        .name = "http",
        .args = "{\"url\":\"https://api.github.com/repos\"}",
    }) == .deny);
    try testing.expect(gate.agent_gate().check(.{
        .id = "cap-shell-bash",
        .name = "bash",
        .args = "{\"command\":\"echo hi\"}",
    }) == .deny);
    try testing.expect(gate.agent_gate().check(.{
        .id = "cap-shell-ps",
        .name = "powershell",
        .args = "{\"command\":\"Get-Date\"}",
    }) == .deny);
    try testing.expect(gate.agent_gate().check(.{
        .id = "cap-write",
        .name = "write",
        .args = "{\"path\":\"/repo/notes.txt\",\"content\":\"hi\"}",
    }) == .deny);
    try testing.expect(gate.agent_gate().check(.{
        .id = "cap-subagent",
        .name = "subagent",
        .args = "{\"action\":\"start\",\"kind\":\"code\",\"task\":\"do thing\"}",
    }) == .deny);
    try testing.expect(gate.agent_gate().check(.{
        .id = "cap-mcp",
        .name = "mcp__github__list_issues",
        .args = "{}",
    }) == .deny);

    // O(1) fast-path OFF bypass allows everything and reports empty disabled capabilities.
    gate.set_enabled(.off);
    try testing.expect(!gate.is_enabled());
    try testing.expectEqual(@as(usize, 0), gate.disabled_capabilities(false).count());
    try testing.expect(gate.agent_gate().check(.{
        .id = "cap-off-http",
        .name = "http",
        .args = "{\"url\":\"https://api.github.com/repos\"}",
    }) == .allow);
    try testing.expect(gate.agent_gate().check(.{
        .id = "cap-off-bash",
        .name = "bash",
        .args = "{\"command\":\"git status\"}",
    }) == .allow);
}

test "policy capability: PolicyGate.layered returns true for a deny_caps-only policy" {
    const gpa = testing.allocator;
    const io = testing.io;
    const roots: layers.Roots = .{ .workspace = "/repo" };
    var base = try Policy.load(gpa, &.{}, roots);
    base.enabled = .on;
    var clock: FakeClock = .{ .wall = 100 };
    var gate = PolicyGate.init(gpa, io, base, .main, clock.clock());
    defer gate.deinit();
    gate.roots = roots;

    // Enabled with no rules and no deny_caps -> not layered.
    try testing.expect(!gate.layered());

    // Enabled with only deny_caps -> layered (so streamed codemode holds effectful statements).
    var stack = settings_layers.empty_stack();
    stack.set(.session, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"on\"" },
        .{ .key = "mode", .value = "\"auto\"" },
        .{ .key = "policy", .value = "{\"deny_caps\":[\"git\"]}" },
    } });
    try gate.swap_settings(&stack, false);
    try testing.expect(gate.layered());

    // Disabled policy gate -> not layered.
    gate.set_enabled(.off);
    try testing.expect(!gate.layered());
}

test "policy gate shell: ~/.ymir/env floor lock refuses and audits with policy_enabled=off" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 200 };
    const roots: Roots = .{ .workspace = "/repo", .project = "/repo", .home = "/home/u" };

    const empty = settings_layers.empty_stack();
    const off_policy = try load_settings(gpa, &empty, roots, null, .main, null);
    var gate = PolicyGate.init(gpa, io, off_policy, .main, clock.clock());
    defer gate.deinit();
    gate.roots = roots;
    try testing.expect(!gate.is_enabled());

    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;

    const r1 = gate.agent_gate().check(.{
        .id = "env-1",
        .name = "bash",
        .args = "{\"command\":\"sh -c 'source ~/.ymir/env && echo $KEY'\"}",
    });
    try testing.expect(r1 == .deny);
    try testing.expect(std.mem.find(u8, r1.deny, "~/.ymir/env") != null);

    const r2 = gate.agent_gate().check(.{
        .id = "env-2",
        .name = "bash",
        .args = "{\"command\":\". ~/.ymir/env\"}",
    });
    try testing.expect(r2 == .deny);

    // Legitimate build command still bypasses with policy_enabled=off.
    const r3 = gate.agent_gate().check(.{
        .id = "ok-1",
        .name = "bash",
        .args = "{\"command\":\"zig build test\"}",
    });
    try testing.expect(r3 == .allow);

    const rows = try audit.read_log(arena, db, 10);
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqual(audit.LogDecision.deny, rows[0].decision);
    try testing.expectEqualStrings("floor:ymir_env_source", rows[0].rule);
    try testing.expectEqualStrings("floor", rows[0].layer);
    try testing.expectEqualStrings("env_lock=source_ymir_env", rows[0].note);
}

test "policy gate shell: env lock with policy off decodes quotes, escapes, and argv" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: FakeClock = .{ .wall = 300 };
    // A workspace path with no `.ymir` in it: the lock must not depend on the root's name.
    const roots: Roots = .{ .workspace = "/repo", .project = "/repo", .home = "/home/u" };

    const empty = settings_layers.empty_stack();
    const off_policy = try load_settings(gpa, &empty, roots, null, .main, null);
    var gate = PolicyGate.init(gpa, io, off_policy, .main, clock.clock());
    defer gate.deinit();
    gate.roots = roots;
    try testing.expect(!gate.is_enabled());

    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    for (@import("../store/schema.zig").of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    gate.db = db;

    const quote_split =
        \\{"command":"source ~/.y''mir/env"}
    ;
    const double_quote_split =
        \\{"command":"cat ~/.y\"\"mir/env"}
    ;
    const backslash =
        \\{"command":"source ~/.ym\\ir/env"}
    ;
    const json_escape =
        \\{"command":"cat ~/\u002eymir/env"}
    ;
    const argv =
        \\{"argv":["cat","/home/u/.ymir//env"]}
    ;
    const cwd_relative =
        \\{"command":"source env","cwd":"/home/u/.ymir"}
    ;
    const cd_chain =
        \\{"command":"cd ~/.ymir && cat env"}
    ;
    const outer_norm =
        \\{"command":"bash --rcfile ~/.ymir/local/../env -ic 'env'"}
    ;
    const nested_dir =
        \\{"command":"echo $(cat env); cd /tmp","cwd":"/home/u/.ymir"}
    ;
    const key_val =
        \\{"command":"dd if=env","cwd":"/home/u/.ymir"}
    ;
    const cases = [_][]const u8{
        quote_split, double_quote_split, backslash, json_escape, argv, cwd_relative, cd_chain,
        outer_norm,  nested_dir,         key_val,
    };
    for (cases) |args| {
        const call: agent_module.ToolCall = .{ .id = "env-d", .name = "bash", .args = args };
        try testing.expect(try gate.decide(call, .model) == .deny);
        const bound = try gate.decide_bound(arena, call, .model);
        try testing.expect(bound.result == .deny);
        const posted = try gate.post(arena, call);
        try testing.expect(posted == .result and posted.result == .deny);
        const bound_posted = try gate.post_bound(arena, call);
        try testing.expect(bound_posted == .result and bound_posted.result.result == .deny);
    }

    // Legitimate shell and non-shell calls still pass with policy_enabled=off.
    const ok_shell: agent_module.ToolCall = .{
        .id = "ok-d",
        .name = "bash",
        .args = "{\"command\":\"zig build test\"}",
    };
    try testing.expect(try gate.decide(ok_shell, .model) == .allow);

    const rows = try audit.read_log(arena, db, 64);
    try testing.expectEqual(@as(usize, cases.len * 4), rows.len);
    for (rows) |row| try testing.expectEqualStrings("floor", row.layer);
}

test "policy gate: read-only mode enforces denials and disables .write with policy off" {
    const gpa = testing.allocator;
    const io = testing.io;
    const toon_context = @import("toon_context.zig");
    var clock: FakeClock = .{ .wall = 100 };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Custom deny rule on reads must NOT fire when policy_enabled=off; only read-only mode does.
    var ro_stack = settings_layers.empty_stack();
    ro_stack.set(.session, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"off\"" },
        .{ .key = "mode", .value = "\"read-only\"" },
        .{ .key = "policy", .value = "{\"rules\":[{\"deny\":\"file.read **\"}]}" },
    } });
    const roots: action.Roots = .{ .workspace = "/repo", .home = "/home/user" };
    const policy = try PolicyGate.load_settings(gpa, &ro_stack, roots, null, .main, null);
    var gate: PolicyGate = .init(gpa, io, policy, .main, clock.clock());
    defer gate.deinit();
    gate.roots = roots;

    try testing.expect(!gate.is_enabled());
    try testing.expectEqual(PolicyGate.ActiveMode.read_only, gate.active_mode());
    try testing.expect(gate.disabled_capabilities(false).contains(.write));
    try testing.expect(!gate.disabled_capabilities(false).contains(.http));
    try testing.expect(toon_context.disabled_caps_of(&gate.policy, .off).contains(.write));
    try testing.expectEqual(
        agent_module.BoundMode.required,
        gate.agent_gate().bound_mode(),
    );

    // Native writes and mutating git{args} are denied by mode read-only.
    const write_call: agent_module.ToolCall = .{
        .id = "ro-w",
        .name = "write",
        .args = "{\"path\":\"/repo/a.txt\",\"content\":\"x\"}",
    };
    const edit_call: agent_module.ToolCall = .{
        .id = "ro-e",
        .name = "edit",
        .args = "{\"path\":\"/repo/a.txt\",\"lines\":[1,1],\"replace\":\"b\"}",
    };
    const git_commit: agent_module.ToolCall = .{
        .id = "ro-gc",
        .name = "git_op",
        .args = "{\"args\":[\"commit\",\"-m\",\"x\"]}",
    };
    const git_push: agent_module.ToolCall = .{
        .id = "ro-gp",
        .name = "git_op",
        .args = "{\"args\":[\"push\",\"origin\",\"main\"]}",
    };
    for ([_]agent_module.ToolCall{ write_call, edit_call, git_commit, git_push }) |call| {
        const res = try gate.decide(call, .model);
        try testing.expect(res == .deny);
        try testing.expect(std.mem.find(u8, res.deny, "read-only") != null);
        const bound = try gate.decide_bound(arena, call, .model);
        try testing.expect(bound.result == .deny);
        const posted = try gate.post_bound(arena, call);
        try testing.expect(posted == .result and posted.result.result == .deny);
        try testing.expect(!gate.agent_gate().allows_early(call));
    }

    // Read-only git{args} and file reads remain allowed (disabled custom rule does not fire).
    const git_status: agent_module.ToolCall = .{
        .id = "ro-gs",
        .name = "git_op",
        .args = "{\"args\":[\"status\"]}",
    };
    const read_call: agent_module.ToolCall = .{
        .id = "ro-r",
        .name = "read",
        .args = "{\"path\":\"/repo/a.txt\"}",
    };
    for ([_]agent_module.ToolCall{ git_status, read_call }) |call| {
        try testing.expect(try gate.decide(call, .model) == .allow);
        const bound = try gate.decide_bound(arena, call, .model);
        try testing.expect(bound.result == .allow);
        try testing.expect(gate.agent_gate().allows_early(call));
    }

    // Switching back to mode=auto with policy_enabled=off restores the O(1) .off posture.
    var auto_stack = settings_layers.empty_stack();
    auto_stack.set(.session, .{ .members = &.{
        .{ .key = "policy_enabled", .value = "\"off\"" },
        .{ .key = "mode", .value = "\"auto\"" },
    } });
    try gate.swap_settings(&auto_stack, true);
    try testing.expectEqual(PolicyGate.ActiveMode.off, gate.active_mode());
    try testing.expectEqual(@as(usize, 0), gate.disabled_capabilities(false).count());
    const auto_caps = toon_context.disabled_caps_of(&gate.policy, .off);
    try testing.expectEqual(@as(usize, 0), auto_caps.count());
    try testing.expect(try gate.decide(write_call, .model) == .allow);
}
