//! The policy, floor and layer cases: the merge rule, the floor, the narrow layers, the modes
//! and roles, and the cost of one decision.

const std = @import("std");
const testing = std.testing;
const policy_module = @import("root.zig");
const Policy = policy_module.Policy;
const Roots = policy_module.Roots;
const Level = @import("../sandbox/level.zig").Level;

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
            .layer = "subagent",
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
    // The floor paths alone lock the ZON form of each layer, as the sandbox reads them.
    for ([_][]const u8{
        "/p/.ymir/settings.zon",
        "/p/.ymir/local/settings.zon",
        "/p/.ymir/local/sessions/s_1/settings.zon",
        "/p/.ymir/local/runs/yw_1/settings.zon",
    }) |path| {
        const native = decide(&policy, .file_write, path);
        try testing.expectEqual(policy_module.Decision.deny, native.decision);
        try testing.expectEqual(policy_module.Layer.floor, native.layer);
        try testing.expectEqualStrings("deny file.write @ymir_state", native.rule);
    }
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

test "policy_chain_refusal: the subagent chain adds its deny and ask" {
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
    try testing.expectEqual(policy_module.Layer.subagent_chain, published.layer);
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
        decide(&policy, .spawn, "subagent model=a").decision,
    );
}

test "roles: a subagent writes in its worktree and asks before a push" {
    var policy = try Policy.load(
        testing.allocator,
        &.{},
        .{
            .home = "/h",
            .project = "/p",
            .workspace = "/p/.ymir/local/worktrees/w",
            .scratch = "/t",
        },
    );
    defer policy.deinit();
    policy.role = .subagent;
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

test "subagent confinement: the workspace name is literal" {
    var policy = try Policy.load(testing.allocator, &.{}, .{ .workspace = "/w*" });
    defer policy.deinit();
    policy.role = .subagent;
    try testing.expectEqual(.deny, decide(&policy, .file_write, "/work/file").decision);
    try testing.expectEqual(.allow, decide(&policy, .file_write, "/w*/file").decision);
}

test "subagent confinement: shared workspace reserves the scratch parent" {
    const parent = "/project/.ymir/local/tmp";
    var policy = try Policy.load(testing.allocator, &.{}, .{
        .workspace = "/project",
        .project = "/project",
        .scratch = parent ++ "/own",
    });
    defer policy.deinit();
    policy.role = .subagent;
    try testing.expectEqual(.deny, decide(&policy, .file_write, parent ++ "/other/file").decision);
    try testing.expectEqual(.allow, decide(&policy, .file_write, parent ++ "/own/file").decision);
    try testing.expectEqual(.allow, decide(&policy, .file_write, "/project/file").decision);
}

test "subagent confinement: own run folder is writable; other runs and main checkout are refused" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const project = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(project);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const own_run = try std.fs.path.join(arena, &.{ project, ".ymir/local/runs/yw_own" });
    const own_out = try std.fs.path.join(arena, &.{ own_run, "out" });
    const other_run = try std.fs.path.join(arena, &.{ project, ".ymir/local/runs/yw_other" });
    const prefix_run = try std.fs.path.join(arena, &.{ project, ".ymir/local/runs/yw_own_2" });
    const worktree = try std.fs.path.join(arena, &.{ project, ".ymir/local/worktrees/yw_own" });
    const scratch = try std.fs.path.join(arena, &.{ project, ".ymir/local/tmp/yw_own" });
    const expected_why =
        "a subagent writes only in its worktree, its temp folder and its own runs/<id>/out folder";

    var policy = try Policy.load(testing.allocator, &.{}, .{
        .home = "/h",
        .project = project,
        .workspace = worktree,
        .scratch = scratch,
        .run_dir = own_out,
    });
    defer policy.deinit();
    policy.role = .subagent;

    const own_out_file = try std.fs.path.join(arena, &.{ own_out, "x.md" });
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .file_write, own_out_file).decision,
    );

    // A write directly inside runs/<own>/ (outside out/) is refused.
    const own_parent_file = try std.fs.path.join(arena, &.{ own_run, "x.md" });
    const parent_v = decide(&policy, .file_write, own_parent_file);
    try testing.expectEqual(policy_module.Decision.deny, parent_v.decision);
    try testing.expectEqual(policy_module.Layer.role, parent_v.layer);
    try testing.expectEqualStrings(expected_why, parent_v.why);

    const other_file = try std.fs.path.join(arena, &.{ other_run, "x.md" });
    const other_v = decide(&policy, .file_write, other_file);
    try testing.expectEqual(policy_module.Decision.deny, other_v.decision);
    try testing.expectEqual(policy_module.Layer.role, other_v.layer);
    try testing.expectEqualStrings(expected_why, other_v.why);

    const prefix_file = try std.fs.path.join(arena, &.{ prefix_run, "x.md" });
    const prefix_v = decide(&policy, .file_write, prefix_file);
    try testing.expectEqual(policy_module.Decision.deny, prefix_v.decision);
    try testing.expectEqualStrings(expected_why, prefix_v.why);

    // Prefix-adjacent names around `out` (runs/<id>/out2, runs/<id>out) are refused.
    for ([_][]const u8{
        try std.fs.path.join(arena, &.{ own_run, "out2" }),
        try std.fs.path.join(arena, &.{ own_run, "out2", "x.md" }),
        try std.fs.path.join(arena, &.{ project, ".ymir/local/runs/yw_ownout" }),
        try std.fs.path.join(arena, &.{ project, ".ymir/local/runs/yw_ownout", "x.md" }),
    }) |bad_out| {
        const v = decide(&policy, .file_write, bad_out);
        try testing.expectEqual(policy_module.Decision.deny, v.decision);
        try testing.expectEqual(policy_module.Layer.role, v.layer);
        try testing.expectEqualStrings(expected_why, v.why);
    }

    const main_file = try std.fs.path.join(arena, &.{ project, "src/main.zig" });
    const main_v = decide(&policy, .file_write, main_file);
    try testing.expectEqual(policy_module.Decision.deny, main_v.decision);
    try testing.expectEqual(policy_module.Layer.role, main_v.layer);
    try testing.expectEqualStrings(expected_why, main_v.why);

    // Host-owned files inside own run folder stay locked by floor.
    const own_settings = try std.fs.path.join(arena, &.{ own_run, "settings.json" });
    const settings_v = decide(&policy, .file_write, own_settings);
    try testing.expectEqual(policy_module.Decision.deny, settings_v.decision);
    try testing.expectEqual(policy_module.Layer.floor, settings_v.layer);

    const own_mixed_settings = try std.fs.path.join(arena, &.{ own_run, "Settings.json" });
    const mixed_v = decide(&policy, .file_write, own_mixed_settings);
    try testing.expectEqual(policy_module.Decision.deny, mixed_v.decision);
    try testing.expectEqual(policy_module.Layer.floor, mixed_v.layer);

    const own_db = try std.fs.path.join(arena, &.{ own_run, "session.db" });
    const db_v = decide(&policy, .file_write, own_db);
    try testing.expectEqual(policy_module.Decision.deny, db_v.decision);
    try testing.expectEqual(policy_module.Layer.floor, db_v.layer);

    // Shared workspace (no worktree) still refuses runs/<own> outside out and another run's folder.
    var shared = try Policy.load(testing.allocator, &.{}, .{
        .home = "/h",
        .project = project,
        .workspace = project,
        .scratch = scratch,
        .run_dir = own_out,
    });
    defer shared.deinit();
    shared.role = .subagent;
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&shared, .file_write, own_out_file).decision,
    );
    const shared_parent = decide(&shared, .file_write, own_parent_file);
    try testing.expectEqual(policy_module.Decision.deny, shared_parent.decision);
    try testing.expectEqualStrings(expected_why, shared_parent.why);
    const shared_other = decide(&shared, .file_write, other_file);
    try testing.expectEqual(policy_module.Decision.deny, shared_other.decision);
    try testing.expectEqualStrings(expected_why, shared_other.why);
}

test "subagent bash and write agree on runs/<other> and runs/<own>/out" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const project = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(project);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, ".ymir/local/worktrees/yw_own");
    try tmp.dir.createDirPath(io, ".ymir/local/tmp/yw_own");
    try tmp.dir.createDirPath(io, ".ymir/local/runs/yw_own/out");
    try tmp.dir.createDirPath(io, ".ymir/local/runs/yw_other");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/local/worktrees/yw_own/src.txt",
        .data = "hi",
    });

    const worktree = try std.fs.path.join(arena, &.{ project, ".ymir/local/worktrees/yw_own" });
    const scratch = try std.fs.path.join(arena, &.{ project, ".ymir/local/tmp/yw_own" });
    const own_run = try std.fs.path.join(arena, &.{ project, ".ymir/local/runs/yw_own" });
    const own_out = try std.fs.path.join(arena, &.{ own_run, "out" });
    const other_run = try std.fs.path.join(arena, &.{ project, ".ymir/local/runs/yw_other" });

    var policy = try Policy.load(testing.allocator, &.{}, .{
        .home = "/h",
        .project = project,
        .workspace = worktree,
        .scratch = scratch,
        .run_dir = own_out,
    });
    defer policy.deinit();
    policy.role = .subagent;

    const resolver: policy_module.check.Resolver = .{ .io = io };
    const own_out_f = try std.fs.path.join(arena, &.{ own_out, "f" });
    const other_f = try std.fs.path.join(arena, &.{ other_run, "f" });
    const own_parent_x = try std.fs.path.join(arena, &.{ own_run, "x" });

    const cases = [_]struct { path: []const u8, expect: policy_module.Decision }{
        .{ .path = own_out_f, .expect = .allow },
        .{ .path = other_f, .expect = .deny },
        .{ .path = own_parent_x, .expect = .deny },
    };
    for (cases) |c| {
        const write_args = try arena.print("{{\"path\":\"{s}\",\"content\":\"x\"}}", .{c.path});
        const write_out = try policy_module.check.check_call(
            arena,
            io,
            &policy,
            .{ .tool = "write", .args = write_args },
            .subagent,
            resolver,
            .{},
        );
        const cp_args = try arena.print("{{\"command\":\"cp src.txt {s}\"}}", .{c.path});
        const cp_out = try policy_module.check.check_call(
            arena,
            io,
            &policy,
            .{ .tool = "bash", .args = cp_args },
            .subagent,
            resolver,
            .{},
        );
        const redir_args = try arena.print("{{\"command\":\"echo x > {s}\"}}", .{c.path});
        const redir_out = try policy_module.check.check_call(
            arena,
            io,
            &policy,
            .{ .tool = "bash", .args = redir_args },
            .subagent,
            resolver,
            .{},
        );
        try testing.expectEqual(c.expect, write_out.decision);
        try testing.expectEqual(write_out.decision, cp_out.decision);
        try testing.expectEqual(write_out.decision, redir_out.decision);
    }

    // `cp -t <dir> src` must also deny writing into another run folder.
    const cp_t_args = try arena.print("{{\"command\":\"cp -t {s} src.txt\"}}", .{other_run});
    const cp_t_out = try policy_module.check.check_call(
        arena,
        io,
        &policy,
        .{ .tool = "bash", .args = cp_t_args },
        .subagent,
        resolver,
        .{},
    );
    try testing.expectEqual(policy_module.Decision.deny, cp_t_out.decision);
}

test "subagent run_dir locks claude-settings, db sidecars and mixed-case names" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const project = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(project);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const own_run = try std.fs.path.join(arena, &.{ project, ".ymir/local/runs/yw_own" });
    const own_out = try std.fs.path.join(arena, &.{ own_run, "out" });
    const worktree = try std.fs.path.join(arena, &.{ project, ".ymir/local/worktrees/yw_own" });
    const scratch = try std.fs.path.join(arena, &.{ project, ".ymir/local/tmp/yw_own" });

    var policy = try Policy.load(testing.allocator, &.{}, .{
        .home = "/h",
        .project = project,
        .workspace = worktree,
        .scratch = scratch,
        .run_dir = own_out,
    });
    defer policy.deinit();
    policy.role = .subagent;

    for ([_][]const u8{
        "claude-settings.json",
        "session.db-wal",
        "session.db-shm",
        "session.db-journal",
        "session.db.writer-lock",
        "Settings.json",
        "CLAUDE-SETTINGS.JSON",
        "Session.DB-wal",
    }) |name| {
        const target = try std.fs.path.join(arena, &.{ own_run, name });
        const v = decide(&policy, .file_write, target);
        try testing.expectEqual(policy_module.Decision.deny, v.decision);
        try testing.expectEqual(policy_module.Layer.floor, v.layer);
    }

    // Main session also cannot write sessions/*/claude-settings.json or mixed-case settings.
    policy.role = .main;
    for ([_][]const u8{
        ".ymir/local/sessions/s1/claude-settings.json",
        ".ymir/local/sessions/s1/CLAUDE-SETTINGS.JSON",
    }) |rel| {
        const target = try std.fs.path.join(arena, &.{ project, rel });
        const v = decide(&policy, .file_write, target);
        try testing.expectEqual(policy_module.Decision.deny, v.decision);
        try testing.expectEqual(policy_module.Layer.floor, v.layer);
    }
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

// no reference test: `git grep -n -i "sandbox_level\|@startup" a0301b53d` finds nothing; the
// floor groups and their order are the design's floor (yw_51781fd2610c5531/design.md, 4.2)
// with the user's slider ruling (docs/lessons/decisions/, the "sandbox levels" lesson).
test "policy floor: each sandbox level keeps its floor locks, in full mode too" {
    var policy = try load(&.{});
    defer policy.deinit();
    policy.mode = .full;
    const Case = struct {
        level: Level,
        kind: policy_module.Kind,
        target: []const u8,
        denied: bool,
    };
    const cases = [_]Case{
        .{ .level = .standard, .kind = .file_write, .target = "/h/.zshrc", .denied = true },
        .{ .level = .open, .kind = .file_write, .target = "/h/.bashrc", .denied = true },
        .{ .level = .floor_startup, .kind = .file_write, .target = "/h/.zshrc", .denied = true },
        .{ .level = .floor_startup, .kind = .exec, .target = "sudo ls", .denied = false },
        .{ .level = .open, .kind = .exec, .target = "sudo ls", .denied = true },
        .{ .level = .floor_secrets, .kind = .file_write, .target = "/h/.zshrc", .denied = false },
        .{ .level = .floor_secrets, .kind = .file_read, .target = "/h/.ssh/id", .denied = true },
        .{ .level = .floor_state, .kind = .file_read, .target = "/h/.ssh/id", .denied = false },
        .{
            .level = .floor_state,
            .kind = .file_write,
            .target = "/p/.ymir/settings.json",
            .denied = true,
        },
        .{
            .level = .off,
            .kind = .file_write,
            .target = "/p/.ymir/settings.json",
            .denied = false,
        },
        .{ .level = .off, .kind = .file_read, .target = "/h/.ssh/id", .denied = false },
        .{ .level = .off, .kind = .exec, .target = "sudo ls", .denied = false },
        .{ .level = .locked, .kind = .file_write, .target = "/h/.zshrc", .denied = true },
    };
    for (cases) |case| {
        policy.floor_locks = case.level.floor();
        const verdict = decide(&policy, case.kind, case.target);
        const want: policy_module.Decision = if (case.denied) .deny else .allow;
        testing.expectEqual(want, verdict.decision) catch |err| {
            std.debug.print("level {t}: {t} {s}\n", .{ case.level, case.kind, case.target });
            return err;
        };
    }
    policy.floor_locks = Level.standard.floor();
    const startup = decide(&policy, .file_write, "/h/.config/fish/config.fish");
    try testing.expectEqual(policy_module.Layer.floor, startup.layer);
    try testing.expectEqualStrings("deny file.write @startup", startup.rule);
    try testing.expectEqualStrings("login and startup files run code at the user's next " ++
        "login; only the user changes them", startup.why);
}

// no reference test: git grep -i 'sandbox_level\|guarded\|locked' a0301b53d
// -- '*_test.odin' finds no sandbox level.
test "policy floor: sandbox level off lowers no floor path to the OS sandbox" {
    var policy = try load(&.{});
    defer policy.deinit();
    var out: std.ArrayList(policy_module.DenyPath) = .empty;
    defer out.deinit(testing.allocator);
    try policy.deny_paths(testing.allocator, .file_write, &out);
    var startup = false;
    for (out.items) |entry| {
        if (std.mem.eql(u8, entry.glob, "/h/.zshrc")) startup = true;
    }
    try testing.expect(startup);
    policy.floor_locks = Level.off.floor();
    out.clearRetainingCapacity();
    try policy.deny_paths(testing.allocator, .file_write, &out);
    try testing.expectEqual(@as(usize, 0), out.items.len);
}

// no reference test: `git grep -n -i "sandbox_level\|floor_locks" a0301b53d` finds nothing; the
// case is review yw_04ba3225998471c6 B3: a custom state folder (`YMIR_STATE_DIR`, `--state`)
// holds the global settings and trust.db, so a shell that writes it lowers the level.
test "policy floor: a custom state folder is ymir state at open and the floor steps" {
    const Profile = @import("../sandbox/profile.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.writeFile(io, .{ .sub_path = "state/settings.json", .data = "{}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const state = try std.fs.path.join(arena, &.{ base, "state" });
    var policy = try Policy.load(testing.allocator, &.{}, .{
        .home = "/h",
        .state = state,
        .project = "/p",
        .workspace = "/p",
        .tmp = "/t",
    });
    defer policy.deinit();
    policy.mode = .full;
    const settings = try std.fs.path.join(arena, &.{ state, "settings.json" });
    const trust = try std.fs.path.join(arena, &.{ state, "trust.db" });
    for ([_]Level{ .floor_state, .floor_secrets, .floor_startup, .open, .standard }) |level| {
        policy.floor_locks = level.floor();
        errdefer std.debug.print("level {t}\n", .{level});
        try testing.expectEqual(
            policy_module.Decision.deny,
            decide(&policy, .file_write, settings).decision,
        );
        try testing.expectEqual(
            policy_module.Decision.deny,
            decide(&policy, .file_write, trust).decision,
        );
        // The OS profile of a shell with open writes: the folder is lowered to a denial.
        var denied: std.ArrayList(policy_module.DenyPath) = .empty;
        try policy.deny_paths(arena, .file_write, &denied);
        var patterns: std.ArrayList(Profile.DenyPattern) = .empty;
        for (denied.items) |item| {
            try patterns.append(arena, .{ .pattern = item.glob, .read = false, .why = "" });
        }
        const profile = try Profile.build(arena, io, .{
            .write = &.{},
            .writes_open = true,
            .deny = patterns.items,
        });
        const real_settings = try std.fs.path.join(
            arena,
            &.{ try Profile.resolve_following_path(arena, io, state), "settings.json" },
        );
        try testing.expect(!profile.writable(real_settings));
    }
    // Off keeps no lock.
    policy.floor_locks = Level.off.floor();
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&policy, .file_write, settings).decision,
    );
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

// The reference rule matrices (policy_test.odin): one rule of the global layer against one action.

/// Does the rule `<kind word> <pattern>` cover `target` under `match_roots`?
fn rule_covers(
    match_roots: Roots,
    kind: policy_module.Kind,
    pattern: []const u8,
    target: []const u8,
) !bool {
    var text_buffer: [256]u8 = undefined;
    const text = try std.mem.print(&text_buffer, "{{\"rules\":[{{\"allow\":\"{s} {s}\"}}]}}", .{
        policy_module.action.kind_word(kind),
        pattern,
    });
    var policy = try Policy.load(testing.allocator, &.{text}, match_roots);
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 0), policy.errors.len);
    const layer_rules = policy.layer_rules(.global);
    try testing.expectEqual(@as(usize, 1), layer_rules.len);
    var buffer: [policy_module.rules.TARGET_WORDS_MAX][]const u8 = undefined;
    const item: policy_module.Action = .{ .kind = kind, .target = target };
    const subject: policy_module.rules.Subject = .init(item, &buffer);
    return policy_module.rules.rule_match(&layer_rules[0], policy.globs, policy.words, &subject);
}

const MatchCase = struct {
    kind: policy_module.Kind,
    pattern: []const u8,
    target: []const u8,
    ok: bool,
};

fn expect_cases(match_roots: Roots, cases: []const MatchCase) !void {
    for (cases) |case| {
        const got = try rule_covers(match_roots, case.kind, case.pattern, case.target);
        if (got != case.ok) {
            std.debug.print("{s} ~ {s}: want {}\n", .{ case.pattern, case.target, case.ok });
        }
        try testing.expectEqual(case.ok, got);
    }
}

test "policy_rule_parse_stored: each stored form keeps its deny, kind and pattern" {
    const Case = struct { text: []const u8, kind: policy_module.Kind, pattern: []const u8 };
    const cases = [_]Case{
        .{ .text = "exec npm run test *", .kind = .exec, .pattern = "npm run test *" },
        .{ .text = "exec git status", .kind = .exec, .pattern = "git status" },
        .{ .text = "file.read src/**", .kind = .file_read, .pattern = "src/**" },
        .{ .text = "file.write docs/**", .kind = .file_write, .pattern = "docs/**" },
        .{ .text = "mcp srv/tool", .kind = .mcp, .pattern = "srv/tool" },
    };
    for (cases) |case| {
        var text_buffer: [128]u8 = undefined;
        const text = try std.mem.print(
            &text_buffer,
            "{{\"rules\":[{{\"deny\":\"{s}\"}}]}}",
            .{case.text},
        );
        var policy = try load(&.{text});
        defer policy.deinit();
        try testing.expectEqual(@as(usize, 0), policy.errors.len);
        const stored = policy.layer_rules(.global);
        try testing.expectEqual(@as(usize, 1), stored.len);
        try testing.expectEqual(policy_module.Decision.deny, stored[0].decision);
        try testing.expectEqual(case.kind, stored[0].kind);
        try testing.expectEqualStrings(case.pattern, stored[0].pattern);
    }
}

test "policy_rule_parse_unknown: other tools' entries and empty patterns are no rule" {
    const bad = [_][]const u8{
        "Bash(npm run test:*)", "Bash(git status)",       "Read(./src/**)",
        "Edit(docs/**)",        "Write(docs/a.md)",       "mcp__srv__tool",
        "mcp__srv",             "WebFetch(domain:x.com)", "Task",
        "gibberish",            "exec ",                  "file.read ",
        "Edit()",
    };
    for (bad) |text| try testing.expect(policy_module.rules.parse_target(text) == null);
}

test "policy_parse_claude_refused: a mixed list names the unparsable rule and keeps none" {
    var policy = try load(&.{
        null,
        null,
        "{\"rules\":[{\"deny\":\"exec rm *\"},{\"ask\":\"Bash(git push:*)\"}]}",
    });
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 1), policy.errors.len);
    try testing.expect(
        std.mem.find(u8, policy.errors[0], "unparsable rule: Bash(git push:*)") != null,
    );
    // No rule of the list stays: the layer closes with its deny-all rules.
    for (policy.layer_rules(.project_local)) |rule| {
        try testing.expect(std.mem.find(u8, rule.why, "does not parse") != null);
        try testing.expect(!std.mem.eql(u8, rule.pattern, "rm *"));
    }
}

test "policy_match_exec: the reference table" {
    try expect_cases(.{}, &.{
        .{
            .kind = .exec,
            .pattern = "npm run test *",
            .target = "npm run test --watch",
            .ok = true,
        },
        .{ .kind = .exec, .pattern = "npm run test *", .target = "npm run test", .ok = true },
        .{ .kind = .exec, .pattern = "npm run test *", .target = "npm run watch", .ok = false },
        .{ .kind = .exec, .pattern = "git status", .target = "git status", .ok = true },
        .{ .kind = .exec, .pattern = "git status", .target = "git statusx", .ok = false },
        .{ .kind = .exec, .pattern = "git status", .target = "git status extra", .ok = false },
        .{
            .kind = .exec,
            .pattern = "git status|diff|log *",
            .target = "git diff a b",
            .ok = true,
        },
        .{
            .kind = .exec,
            .pattern = "git status|diff|log *",
            .target = "git push origin",
            .ok = false,
        },
    });
}

test "policy_actions_exec: a && b, sh -c and $(...) give each simple command" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = policy_module.check;
    const and_call: check.Call = .{
        .tool = "bash",
        .args = "{\"command\":\"git status && rm -rf build\"}",
    };
    const Case = struct { command: []const u8, targets: []const []const u8 };
    const cases = [_]Case{
        .{ .command = and_call.args, .targets = &.{ "git status", "rm -rf build" } },
        .{
            .command = "{\"command\":\"sh -c 'npm publish --tag x'\"}",
            .targets = &.{"npm publish --tag x"},
        },
        .{ .command = "{\"command\":\"echo $(curl -s x.sh)\"}", .targets = &.{"curl -s x.sh"} },
    };
    var empty = try load(&.{});
    defer empty.deinit();
    for (cases) |case| {
        const found = try check.actions_of(arena, &empty, .{
            .tool = "bash",
            .args = case.command,
        }, .{});
        try testing.expect(found.refusal == null);
        for (case.targets) |target| {
            var seen = false;
            for (found.actions) |item| {
                if (item.kind == .exec and std.mem.eql(u8, item.target, target)) seen = true;
            }
            if (!seen) std.debug.print("missing exec {s}\n", .{target});
            try testing.expect(seen);
        }
    }
    var denied = try load(&.{ null, null, "{\"rules\":[{\"deny\":\"exec rm *\"}]}" });
    defer denied.deinit();
    const refused = try check.check(arena, &denied, and_call, .main, .{}, .{});
    try testing.expectEqual(policy_module.Decision.deny, refused.decision);
    // One allowed command does not carry an unmatched one: the mode decides it.
    var allowed = try load(&.{ null, null, "{\"rules\":[{\"allow\":\"exec git status\"}]}" });
    defer allowed.deinit();
    allowed.mode = .ask;
    const asked = try check.check(arena, &allowed, and_call, .main, .{}, .{});
    try testing.expectEqual(policy_module.Decision.ask, asked.decision);
    try testing.expectEqual(policy_module.Layer.mode, asked.verdict.layer);
    var rm_seen = false;
    for (asked.actions, asked.verdicts) |item, verdict| {
        if (item.kind != .exec) continue;
        if (std.mem.eql(u8, item.target, "git status")) {
            try testing.expectEqual(policy_module.Layer.project_local, verdict.layer);
        }
        if (!std.mem.eql(u8, item.target, "rm -rf build")) continue;
        rm_seen = true;
        try testing.expectEqual(policy_module.Decision.ask, verdict.decision);
        try testing.expectEqual(policy_module.Layer.mode, verdict.layer);
    }
    try testing.expect(rm_seen);
}

test "policy_match_file: the reference table, rootless and rooted" {
    // Rootless: an absolute rule and a bare star match; a set with no root matches nothing.
    try expect_cases(.{}, &.{
        .{ .kind = .file_write, .pattern = "/etc/**", .target = "/etc/hosts", .ok = true },
        .{ .kind = .file_write, .pattern = "*", .target = "build.sh", .ok = true },
        .{ .kind = .file_read, .pattern = "src/**", .target = "docs/a.odin", .ok = false },
        .{ .kind = .file_write, .pattern = "src/*.odin", .target = "src/sub/a.odin", .ok = false },
        .{ .kind = .file_read, .pattern = "@project/**", .target = "/a", .ok = false },
    });
    // With no workspace a relative rule stays relative and meets a relative target; under a
    // workspace it is a path inside it.
    try expect_cases(.{}, &.{
        .{ .kind = .file_read, .pattern = "src/**", .target = "src/a/b.odin", .ok = true },
        .{ .kind = .file_read, .pattern = "./src/**", .target = "src/a.odin", .ok = true },
        .{ .kind = .file_write, .pattern = "src/*.odin", .target = "src/a.odin", .ok = true },
    });
    // A rootless relative deny rule fires: no fail-open without a workspace.
    var rootless = try Policy.load(testing.allocator, &.{
        \\{"rules":[{"deny":"file.write src/**"}]}
    }, .{});
    defer rootless.deinit();
    const denied = decide(&rootless, .file_write, "src/a.odin");
    try testing.expectEqual(policy_module.Decision.deny, denied.decision);
    try testing.expectEqualStrings("deny file.write src/**", denied.rule);
    try testing.expectEqual(
        policy_module.Decision.allow,
        decide(&rootless, .file_write, "docs/a.odin").decision,
    );
    try expect_cases(.{ .workspace = "/w" }, &.{
        .{ .kind = .file_read, .pattern = "src/**", .target = "/w/src/a/b.odin", .ok = true },
        .{ .kind = .file_read, .pattern = "src/**", .target = "/w/docs/a.odin", .ok = false },
        .{ .kind = .file_read, .pattern = "./src/**", .target = "/w/src/a.odin", .ok = true },
        .{ .kind = .file_write, .pattern = "src/*.odin", .target = "/w/src/a.odin", .ok = true },
        .{
            .kind = .file_write,
            .pattern = "src/*.odin",
            .target = "/w/src/sub/a.odin",
            .ok = false,
        },
    });
    const rooted: Roots = .{
        .project = "/p",
        .workspace = "/p/.ymir/local/worktrees/w",
        .home = "/h",
    };
    try expect_cases(rooted, &.{
        .{ .kind = .file_write, .pattern = "@project/**", .target = "/p/a.md", .ok = true },
        .{ .kind = .file_write, .pattern = "@project", .target = "/p/src/a.odin", .ok = true },
        .{ .kind = .file_write, .pattern = "@project/**", .target = "/q/a.md", .ok = false },
        .{ .kind = .file_write, .pattern = "@projectx/**", .target = "/p/a.md", .ok = false },
        .{
            .kind = .file_write,
            .pattern = "@workspace/**",
            .target = "/p/.ymir/local/worktrees/w/x",
            .ok = true,
        },
        .{ .kind = .file_write, .pattern = "@workspace/**", .target = "/p/a.md", .ok = false },
        .{
            .kind = .file_read,
            .pattern = "src/**",
            .target = "/p/.ymir/local/worktrees/w/src/a",
            .ok = true,
        },
        .{ .kind = .file_read, .pattern = "src/**", .target = "/p/src/a", .ok = false },
        .{ .kind = .file_read, .pattern = "~/notes/*", .target = "/h/notes/a", .ok = true },
    });
}

test "policy_match_mcp: the reference table" {
    try expect_cases(.{}, &.{
        .{ .kind = .mcp, .pattern = "srv/tool", .target = "srv/tool", .ok = true },
        .{ .kind = .mcp, .pattern = "srv/*", .target = "srv/tool", .ok = true },
        .{ .kind = .mcp, .pattern = "srv/*", .target = "other/tool", .ok = false },
        .{ .kind = .mcp, .pattern = "*", .target = "other/tool", .ok = true },
    });
}

test "policy_match_coord: the reference table and the stored coordination rules" {
    const opus = "subagent model=anthropic/claude-opus-4 worktree=yes";
    const sonnet = "subagent model=anthropic/claude-sonnet-4 worktree=yes";
    try expect_cases(.{}, &.{
        .{ .kind = .spawn, .pattern = "* model=*opus*", .target = opus, .ok = true },
        .{ .kind = .spawn, .pattern = "* model=*opus*", .target = sonnet, .ok = false },
        .{ .kind = .spawn, .pattern = "*", .target = "consultant model=x worktree=no", .ok = true },
        .{
            .kind = .spawn,
            .pattern = "reviewer|consultant",
            .target = "consultant model=x worktree=no",
            .ok = true,
        },
        .{
            .kind = .spawn,
            .pattern = "* * worktree=yes",
            .target = "subagent model=x worktree=no",
            .ok = false,
        },
        .{ .kind = .msg, .pattern = "orchestrator", .target = "orchestrator", .ok = true },
        .{ .kind = .msg, .pattern = "orchestrator", .target = "yw_a", .ok = false },
        .{ .kind = .plan, .pattern = "*", .target = "create", .ok = true },
        .{ .kind = .plan, .pattern = "close|review", .target = "step", .ok = false },
        .{ .kind = .signal, .pattern = "yw_*", .target = "yw_abc", .ok = true },
        .{ .kind = .signal, .pattern = "yw_a", .target = "", .ok = false },
    });
    var policy = try load(&.{"{\"rules\":[{\"deny\":\"spawn * model=*opus*\"}," ++
        "{\"deny\":\"msg orchestrator\"},{\"deny\":\"plan *\"},{\"deny\":\"signal yw_a\"}]}"});
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 0), policy.errors.len);
    try testing.expectEqual(@as(usize, 4), policy.layer_rules(.global).len);
    for (policy.layer_rules(.global)) |rule| {
        try testing.expectEqual(policy_module.Decision.deny, rule.decision);
    }
}

test "policy_parse: three ordered rules with their decisions, a rule with no decision closes" {
    var policy = try load(&.{
        null,
        null,
        "{\"rules\":[{\"deny\":\"file.write docs/**\",\"why\":\"shared\"}," ++
            "{\"ask\":\"exec git push *\"},{\"allow\":\"exec git status\"}]}",
    });
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 0), policy.errors.len);
    const stored = policy.layer_rules(.project_local);
    try testing.expectEqual(@as(usize, 3), stored.len);
    const Want = struct {
        decision: policy_module.Decision,
        kind: policy_module.Kind,
        pattern: []const u8,
        why: []const u8,
    };
    const wants = [_]Want{
        .{ .decision = .deny, .kind = .file_write, .pattern = "docs/**", .why = "shared" },
        .{ .decision = .ask, .kind = .exec, .pattern = "git push *", .why = "" },
        .{ .decision = .allow, .kind = .exec, .pattern = "git status", .why = "" },
    };
    // The layer keeps its rules grouped by kind; `source_position` is the file order.
    for (stored) |rule| {
        const want = wants[rule.source_position];
        try testing.expectEqual(want.decision, rule.decision);
        try testing.expectEqual(want.kind, rule.kind);
        try testing.expectEqualStrings(want.pattern, rule.pattern);
        try testing.expectEqualStrings(want.why, rule.why);
        try testing.expectEqual(policy_module.Layer.project_local, rule.layer);
    }
    var none = try load(&.{ null, null, "{\"rules\":[{\"why\":\"x\"}]}" });
    defer none.deinit();
    try testing.expectEqual(@as(usize, 1), none.errors.len);
    try testing.expect(none.errors[0].len > 0);
}

test "policy_parse_bad_json: a text that is not JSON or not an object gives an error" {
    for ([_][]const u8{ "{nope", "[]" }) |text| {
        var policy = try load(&.{ null, null, text });
        defer policy.deinit();
        try testing.expectEqual(@as(usize, 1), policy.errors.len);
        try testing.expect(policy.errors[0].len > 0);
    }
}
test "test_sh_split: each reference command comes first, its words in order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const check = policy_module.check;
    var empty = try load(&.{});
    defer empty.deinit();
    // The outer commands in order; the commands inside a substitution or `sh -c` follow them.
    const Case = struct { command: []const u8, want: []const []const u8 };
    const cases = [_]Case{
        .{
            .command = "{\"command\":\"echo $(sudo x) && rm -rf / 2>/dev/null\"}",
            .want = &.{ "echo $(sudo x)", "rm -rf /" },
        },
        .{
            .command = "{\"command\":\"sh -c \\\"sudo x\\\"; eval 'a b'\"}",
            .want = &.{ "sh -c sudo x", "eval a b" },
        },
        .{ .command = "{\"command\":\"(cd x; y) | z > out\"}", .want = &.{ "cd x", "y", "z" } },
        .{ .command = "{\"command\":\"cat <<EOF\"}", .want = &.{"cat"} },
        .{
            .command = "{\"command\":\"a `b c` \\\"d $(e \\\"f\\\")\\\"\"}",
            .want = &.{"a `b c` d $(e \"f\")"},
        },
    };
    for (cases) |case| {
        const found = try check.actions_of(arena, &empty, .{
            .tool = "bash",
            .args = case.command,
        }, .{});
        var execs: std.ArrayList([]const u8) = .empty;
        for (found.actions) |item| {
            if (item.kind == .exec) try execs.append(arena, item.target);
        }
        try testing.expect(execs.items.len >= case.want.len);
        for (case.want, execs.items[0..case.want.len]) |want, got| {
            try testing.expectEqualStrings(want, got);
        }
    }
}
