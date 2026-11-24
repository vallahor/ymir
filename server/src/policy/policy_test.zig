//! The policy, floor and layer cases: the merge rule, the floor, the narrow layers, the modes
//! and roles, and the cost of one decision.

const std = @import("std");
const testing = std.testing;
const policy_module = @import("root.zig");
const Policy = policy_module.Policy;
const Roots = policy_module.Roots;

const roots: Roots = .{ .home = "/h", .project = "/p", .workspace = "/p", .tmp = "/t" };

fn load(layers_json: []const ?[]const u8) !Policy {
    return Policy.load(testing.allocator, layers_json, roots);
}

fn decide(
    policy: *const Policy,
    kind: policy_module.Kind,
    target: []const u8,
) policy_module.Verdict {
    return policy.decide(.{ .kind = kind, .target = target });
}

test "policy_decide_layers: the most local user layer decides" {
    // global asks, project local allows: local wins.
    var policy = try load(&.{
        \\{"rules":[{"ask":"exec git push *"}]}
        ,
        null,
        \\{"rules":[{"allow":"exec git push *"}]}
        ,
    });
    defer policy.deinit();
    const verdict = decide(&policy, .exec, "git push origin main");
    try testing.expectEqual(policy_module.Decision.allow, verdict.decision);
    try testing.expectEqual(policy_module.Layer.project_local, verdict.layer);
    try testing.expectEqualStrings("allow exec git push *", verdict.rule);
    // A session deny beats both.
    var session = try load(&.{
        \\{"rules":[{"allow":"exec git push *"}]}
        ,
        null,
        null,
        \\{"rules":[{"deny":"exec git push *","why":"no pushes today"}]}
        ,
    });
    defer session.deinit();
    const denied = decide(&session, .exec, "git push");
    try testing.expectEqual(policy_module.Decision.deny, denied.decision);
    try testing.expectEqual(policy_module.Layer.session, denied.layer);
    try testing.expectEqualStrings("no pushes today", denied.why);
}

test "policy_decide_layers: inside a layer deny beats ask beats allow, then the longer pattern" {
    var policy = try load(&.{
        \\{"rules":[{"allow":"exec git *"},{"ask":"exec git push *"},{"deny":"exec git push --force *"}]}
        ,
    });
    defer policy.deinit();
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .exec, "git status").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.ask,
        decide(&policy, .exec, "git push origin").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .exec, "git push --force origin").decision,
    );
    var longer = try load(&.{
        \\{"rules":[{"allow":"file.write @project"},{"allow":"file.write src/**"}]}
        ,
    });
    defer longer.deinit();
    try testing.expectEqualStrings(
        "allow file.write src/**",
        decide(&longer, .file_write, "/p/src/a.zig").rule,
    );
}

fn expect_verdict(
    decision: policy_module.Decision,
    layer_name: []const u8,
    rule: []const u8,
    verdict: policy_module.Verdict,
) !void {
    try testing.expectEqual(decision, verdict.decision);
    try testing.expectEqualStrings(layer_name, policy_module.action.layer_name(verdict.layer));
    try testing.expectEqualStrings(rule, verdict.rule);
}

test "policy_decide_layers: the reference layer pairs, one layer's order, the call's actions" {
    const global_ask = "{\"rules\":[{\"ask\":\"exec git push *\"}]}";
    const global_deny = "{\"rules\":[{\"deny\":\"exec git *\"}]}";
    const local_allow = "{\"rules\":[{\"allow\":\"exec git push *\"}]}";
    const session_ask = "{\"rules\":[{\"ask\":\"exec git push *\"}]}";
    const session_allow = "{\"rules\":[{\"allow\":\"exec git *\"}]}";
    const shared_deny = "{\"rules\":[{\"deny\":\"exec git push *\"}]}";
    const shared_allow = "{\"rules\":[{\"allow\":\"exec git *\"}]}";
    const chain_deny = "{\"rules\":[{\"deny\":\"exec git push *\"}]}";
    const Case = struct {
        layers: []const ?[]const u8,
        decision: policy_module.Decision,
        layer: []const u8,
        rule: []const u8,
    };
    const cases = [_]Case{
        // The most local user-owned layer with a match decides.
        .{
            .layers = &.{ global_ask, null, local_allow },
            .decision = .allow,
            .layer = "project",
            .rule = "allow exec git push *",
        },
        .{
            .layers = &.{ global_deny, null, local_allow },
            .decision = .allow,
            .layer = "project",
            .rule = "allow exec git push *",
        },
        .{
            .layers = &.{ null, null, local_allow, session_ask },
            .decision = .ask,
            .layer = "session",
            .rule = "ask exec git push *",
        },
        // The narrow layers add their deny and ask; their allow widens nothing.
        .{
            .layers = &.{ null, shared_deny, local_allow },
            .decision = .deny,
            .layer = "project_shared",
            .rule = "deny exec git push *",
        },
        .{
            .layers = &.{ global_ask, shared_allow },
            .decision = .ask,
            .layer = "global",
            .rule = "ask exec git push *",
        },
        .{
            .layers = &.{ null, null, null, session_allow, chain_deny },
            .decision = .deny,
            .layer = "worker",
            .rule = "deny exec git push *",
        },
    };
    for (cases) |case| {
        var policy = try load(case.layers);
        defer policy.deinit();
        try expect_verdict(
            case.decision,
            case.layer,
            case.rule,
            decide(&policy, .exec, "git push origin"),
        );
    }
    // Inside one layer deny > ask > allow: the literal deny, then without it the ask.
    var one = try load(&.{"{\"rules\":[{\"allow\":\"exec git *\"},{\"ask\":\"exec git push *\"}," ++
        "{\"deny\":\"exec git push origin\"}]}"});
    defer one.deinit();
    try expect_verdict(
        .deny,
        "global",
        "deny exec git push origin",
        decide(&one, .exec, "git push origin"),
    );
    const allow_ask = "{\"rules\":[{\"allow\":\"exec git *\"},{\"ask\":\"exec git push *\"}]}";
    var two = try load(&.{allow_ask});
    defer two.deinit();
    const pushed = decide(&two, .exec, "git push origin");
    try expect_verdict(.ask, "global", "ask exec git push *", pushed);
    // No match in any layer: no rule, the mode decides.
    var none = try load(&.{ global_deny, shared_deny, null, session_ask });
    defer none.deinit();
    try expect_verdict(.allow, "mode", "", decide(&none, .file_write, "/p/docs/a.md"));
    // The most specific rule of the winning decision.
    const two_denies = "{\"rules\":[{\"deny\":\"exec git *\"},{\"deny\":\"exec git push *\"}]}";
    var specific = try load(&.{two_denies});
    defer specific.deinit();
    const named = decide(&specific, .exec, "git push x");
    try expect_verdict(.deny, "global", "deny exec git push *", named);
}

test "policy_decide_layers: two actions of one call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const call: policy_module.check.Call = .{
        .tool = "bash",
        .args = "{\"command\":\"git status > docs/a.md\"}",
    };
    const low = "{\"rules\":[{\"allow\":\"exec git status|diff|log *\"}]}";
    // An allow on one action and no rule on the other: the mode decides the other.
    var policy = try load(&.{ null, null, low });
    defer policy.deinit();
    policy.mode = .ask;
    const asked = try policy_module.check.check(arena, &policy, call, .main, .{}, .{});
    try testing.expectEqual(policy_module.Decision.ask, asked.decision);
    try testing.expectEqual(policy_module.Layer.mode, asked.verdict.layer);
    // A deny on any action denies the call.
    var denied = try load(&.{ null, null, low, "{\"rules\":[{\"deny\":\"file.write docs/**\"}]}" });
    defer denied.deinit();
    const refused = try policy_module.check.check(arena, &denied, call, .main, .{}, .{});
    try testing.expectEqual(policy_module.Decision.deny, refused.decision);
    try testing.expectEqualStrings("deny file.write docs/**", refused.verdict.rule);
}

test "policy_floor: nothing overrides the floor, full mode keeps it" {
    var policy = try load(&.{
        null, null,
        \\{"rules":[{"allow":"file.write **"},{"allow":"exec sudo *"},{"allow":"file.read **"}]}
        ,
    });
    defer policy.deinit();
    policy.mode = .full;
    const state = decide(&policy, .file_write, "/h/.ymir/project.db");
    try testing.expectEqual(policy_module.Decision.deny, state.decision);
    try testing.expectEqual(policy_module.Layer.floor, state.layer);
    try testing.expectEqualStrings("deny file.write @ymir_state", state.rule);
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .file_write, "/p/.ymir/local/settings.json").decision,
    );
    // A session's settings file holds its mode and its sandbox switch.
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .file_write, "/p/.ymir/local/sessions/s_1/settings.json").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .file_write, "/p/.ymir/local/runs/yw_1/settings.json").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .exec, "sudo rm -rf /").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .file_read, "/h/.ssh/id_ed25519").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .file_read, "/p/.env").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .file_read, "/p/.env.example").decision,
    );
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .secret, "aws").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .signal, "ymir").decision);
    // A worktree under the project's state folder is not state.
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .file_write, "/p/.ymir/local/worktrees/w/a.zig").decision,
    );
}

test "policy_shared_file: the shared file only narrows" {
    var policy = try load(&.{
        null,
        \\{"rules":[{"allow":"exec rm *"},{"deny":"exec git push *","why":"the repository forbids pushes"}]}
        ,
        \\{"rules":[{"allow":"exec git push *"}]}
        ,
    });
    defer policy.deinit();
    policy.mode = .ask;
    // The shared allow is ignored: the ask mode decides.
    const removed = decide(&policy, .exec, "rm x");
    try testing.expectEqual(policy_module.Decision.ask, removed.decision);
    try testing.expectEqual(policy_module.Layer.mode, removed.layer);
    // The shared deny wins over the local allow.
    const pushed = decide(&policy, .exec, "git push");
    try testing.expectEqual(policy_module.Decision.deny, pushed.decision);
    try testing.expectEqual(policy_module.Layer.project_shared, pushed.layer);
}

test "policy_chain_refusal: the worker chain adds its deny and ask" {
    var policy = try load(&.{
        \\{"rules":[{"allow":"exec npm *"}]}
        ,
        null,
        null,
        null,
        \\{"rules":[{"ask":"exec npm publish *"},{"allow":"exec curl *"}]}
        ,
    });
    defer policy.deinit();
    const published = decide(&policy, .exec, "npm publish");
    try testing.expectEqual(policy_module.Decision.ask, published.decision);
    try testing.expectEqual(policy_module.Layer.worker_chain, published.layer);
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .exec, "npm test").decision,
    );
}

test "policy that does not parse fails closed" {
    var policy = try load(&.{
        "{\"rules\":[{\"deny\":\"Bash(ls)\"}]}",
        null,
        "{\"rules\":[{\"allow\":\"exec *\"}]}",
    });
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 1), policy.errors.len);
    const verdict = decide(&policy, .exec, "ls");
    try testing.expectEqual(policy_module.Decision.deny, verdict.decision);
    try testing.expectEqual(policy_module.Layer.global, verdict.layer);
    try testing.expect(std.mem.find(u8, verdict.why, "does not parse") != null);
    var bad_json = try load(&.{ null, null, null, "{not json" });
    defer bad_json.deinit();
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&bad_json, .file_read, "/p/a").decision,
    );
}

/// The global layer `text` loads with no error and denies `exec ls` itself.
fn expect_open_deny(text: []const u8) !void {
    var policy = try load(&.{text});
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 0), policy.errors.len);
    const verdict = decide(&policy, .exec, "ls");
    try testing.expectEqual(policy_module.Decision.deny, verdict.decision);
    try testing.expectEqual(policy_module.Layer.global, verdict.layer);
    try testing.expectEqualStrings("deny exec ls", verdict.rule);
    try testing.expect(decide(&policy, .file_read, "/p/a").layer != .global);
}

test "policy_parse: a rules value that is not an array gives no rules and no error" {
    var policy = try load(&.{"{\"rules\":{\"deny\":\"exec ls\"}}"});
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 0), policy.errors.len);
    try testing.expect(decide(&policy, .exec, "ls").layer != .global);
    try testing.expect(decide(&policy, .file_read, "/p/a").layer != .global);
}

test "policy_parse: a decision that is not a string is not read; none left: the layer closes" {
    try expect_open_deny("{\"rules\":[{\"ask\":5,\"deny\":\"exec ls\"}]}");
    var policy = try load(&.{"{\"rules\":[{\"deny\":5}]}"});
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 1), policy.errors.len);
    try testing.expectEqualStrings(
        "global : rule without deny, ask or allow",
        policy.errors[0],
    );
}

test "policy_parse: a long policy text parses whole" {
    const head = "{\"rules\":[{\"deny\":\"exec ls\",\"why\":\"";
    const tail = "\"}]}";
    const text = try testing.allocator.alloc(u8, head.len + 300 * 1024 + tail.len);
    defer testing.allocator.free(text);
    @memcpy(text[0..head.len], head);
    @memset(text[head.len .. text.len - tail.len], 'x');
    @memcpy(text[text.len - tail.len ..], tail);
    try expect_open_deny(text);
}

test "policy_parse: a layer with many rules keeps them all" {
    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try text.writer.writeAll("{\"rules\":[");
    for (0..600) |index| try text.writer.print("{{\"ask\":\"exec tool{d}\"}},", .{index});
    try text.writer.writeAll("{\"deny\":\"exec ls\"}]}");
    try expect_open_deny(text.written());
    var policy = try load(&.{text.written()});
    defer policy.deinit();
    try testing.expectEqualStrings("ask exec tool599", decide(&policy, .exec, "tool599").rule);
}

test "policy_parse: a bad escalate list or entry is skipped; the layer keeps its rules" {
    try expect_open_deny("{\"rules\":[{\"deny\":\"exec ls\"}],\"escalate\":5}");
    const entries = "{\"rules\":[{\"deny\":\"exec ls\"}],\"escalate\":[5," ++
        "{\"match\":\"exec x\",\"to\":\"nobody\"},{\"match\":\"Bash(x)\",\"to\":\"user\"}," ++
        "{\"to\":\"user\"},{\"match\":\"exec make *\",\"to\":\"user\"}]}";
    try expect_open_deny(entries);
    var policy = try load(&.{entries});
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 1), policy.escalations.len);
    try testing.expectEqualStrings("make *", policy.escalations[0].rule.pattern);
}

test "no rule: the mode decides and the verdict names the mode" {
    var policy = try load(&.{});
    defer policy.deinit();
    const auto = decide(&policy, .exec, "make");
    try testing.expectEqual(policy_module.Decision.allow, auto.decision);
    try testing.expectEqual(policy_module.Layer.mode, auto.layer);
    policy.mode = .ask;
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .file_read, "/p/src/a.zig").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.ask,
        decide(&policy, .file_read, "/etc/hosts").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.ask,
        decide(&policy, .file_write, "/p/a").decision,
    );
    policy.mode = .read_only;
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .file_write, "/p/a").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .exec, "git status").decision,
    );
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .exec, "make").decision);
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .spawn, "consultant model=a").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .spawn, "worker model=a").decision,
    );
}

test "roles: a worker writes in its worktree and asks before a push" {
    var policy = try Policy.load(
        testing.allocator,
        &.{},
        .{ .home = "/h", .project = "/p", .workspace = "/p/.ymir/local/worktrees/w", .tmp = "/t" },
    );
    defer policy.deinit();
    policy.role = .worker;
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .file_write, "/p/.ymir/local/worktrees/w/a").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .file_write, "/t/x").decision,
    );
    const outside = decide(&policy, .file_write, "/p/a");
    try testing.expectEqual(policy_module.Decision.deny, outside.decision);
    try testing.expectEqual(policy_module.Layer.role, outside.layer);
    try testing.expectEqual(
        policy_module.Decision.ask,
        decide(&policy, .git, "push.force").decision,
    );
    policy.role = .reviewer;
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .exec, "rm x").decision);
    // A consultant reads only and asks no other consultant.
    policy.role = .consultant;
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .file_write, "/p/.ymir/local/worktrees/w/a").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.deny,
        decide(&policy, .spawn, "consultant model=a").decision,
    );
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .file_read, "/p/src/a.zig").decision,
    );
}

test "deny paths and floor paths" {
    var policy = try load(&.{ null, null, "{\"rules\":[{\"deny\":\"file.write docs/**\"}]}" });
    defer policy.deinit();
    var out: std.ArrayList(policy_module.DenyPath) = .empty;
    defer out.deinit(testing.allocator);
    try policy.deny_paths(testing.allocator, .file_write, &out);
    var found_docs = false;
    var found_state = false;
    for (out.items) |entry| {
        if (std.mem.eql(u8, entry.glob, "/p/docs/**")) found_docs = true;
        if (std.mem.eql(u8, entry.glob, "/h/.ymir/**")) found_state = true;
    }
    try testing.expect(found_docs);
    try testing.expect(found_state);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const floor = try policy_module.floor_paths(arena.allocator(), roots);
    try testing.expect(floor.len > 4);
}

test "policy load has no leak when memory runs out" {
    const run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var policy = try Policy.load(gpa, &.{
                "{\"rules\":[{\"deny\":\"exec git push *\"},{\"allow\":\"file.read src/**\"}]}",
                "{bad",
            }, roots);
            policy.deinit();
        }
    }.run;
    try testing.checkAllAllocationFailures(testing.allocator, run, .{});
}

test "policy decision cost: one decision from cached layers" {
    var policy = try load(&.{
        \\{"rules":[{"ask":"exec git push *"},{"deny":"file.write /etc/**"},{"allow":"exec npm *"}]}
        ,
        \\{"rules":[{"deny":"exec rm -rf *"}]}
        ,
        \\{"rules":[{"allow":"file.write src/**"},{"ask":"exec curl *"}]}
        ,
        \\{"rules":[{"deny":"exec make release *"}]}
        ,
    });
    defer policy.deinit();
    const subjects = [_]policy_module.Action{
        .{ .kind = .exec, .target = "git push origin main" },
        .{ .kind = .file_write, .target = "/p/src/policy/layers.zig" },
        .{ .kind = .file_read, .target = "/p/docs/how-ymir-works.md" },
        .{ .kind = .exec, .target = "zig build test -Dfilter=policy" },
    };
    const rounds: u32 = 20_000;
    const start = std.Io.Timestamp.now(testing.io, .awake);
    var denied: u32 = 0;
    for (0..rounds) |round| {
        const verdict = policy.decide(subjects[round % subjects.len]);
        if (verdict.decision == .deny) denied += 1;
    }
    const elapsed = start.untilNow(testing.io, .awake);
    const ns_each = @divFloor(@as(i96, elapsed.nanoseconds), rounds);
    // Measured in Debug on aarch64-macos: about 600 ns each. The bound only catches a gross
    // regression on a loaded machine; the 1 µs goal is checked by hand with this test.
    try testing.expect(ns_each < 50_000);
    try testing.expectEqual(@as(u32, 0), denied);
}
