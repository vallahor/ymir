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

fn decide(policy: *const Policy, kind: policy_module.Kind, target: []const u8) policy_module.Verdict {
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
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .exec, "git status").decision);
    try testing.expectEqual(policy_module.Decision.ask, decide(&policy, .exec, "git push origin").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .exec, "git push --force origin").decision);
    var longer = try load(&.{
        \\{"rules":[{"allow":"file.write @project"},{"allow":"file.write src/**"}]}
        ,
    });
    defer longer.deinit();
    try testing.expectEqualStrings("allow file.write src/**", decide(&longer, .file_write, "/p/src/a.zig").rule);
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
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/p/.ymir/local/settings.json").decision);
    // A session's settings file holds its mode and its sandbox switch.
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/p/.ymir/local/sessions/s_1/settings.json").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/p/.ymir/local/runs/yw_1/settings.json").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .exec, "sudo rm -rf /").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_read, "/h/.ssh/id_ed25519").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_read, "/p/.env").decision);
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .file_read, "/p/.env.example").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .secret, "aws").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .signal, "ymir").decision);
    // A worktree under the project's state folder is not state.
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .file_write, "/p/.ymir/local/worktrees/w/a.zig").decision);
    // This build's state folders are state too.
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/h/.ymir-zig/planner.db").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/p/.ymir/local-zig/settings.json").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/p/.ymir/local-zig/project.db").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/p/.ymir/local-zig/sessions/s_1/settings.json").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/p/.ymir/local-zig/runs/yw_1/settings.json").decision);
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .file_write, "/p/.ymir/local-zig/worktrees/w/a.zig").decision);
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
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .exec, "npm test").decision);
}

test "policy that does not parse fails closed" {
    var policy = try load(&.{ "{\"rules\":[{\"deny\":\"Bash(ls)\"}]}", null, "{\"rules\":[{\"allow\":\"exec *\"}]}" });
    defer policy.deinit();
    try testing.expectEqual(@as(usize, 1), policy.errors.len);
    const verdict = decide(&policy, .exec, "ls");
    try testing.expectEqual(policy_module.Decision.deny, verdict.decision);
    try testing.expectEqual(policy_module.Layer.global, verdict.layer);
    try testing.expect(std.mem.find(u8, verdict.why, "does not parse") != null);
    var bad_json = try load(&.{ null, null, null, "{not json" });
    defer bad_json.deinit();
    try testing.expectEqual(policy_module.Decision.deny, decide(&bad_json, .file_read, "/p/a").decision);
}

test "no rule: the mode decides and the verdict names the mode" {
    var policy = try load(&.{});
    defer policy.deinit();
    const auto = decide(&policy, .exec, "make");
    try testing.expectEqual(policy_module.Decision.allow, auto.decision);
    try testing.expectEqual(policy_module.Layer.mode, auto.layer);
    policy.mode = .ask;
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .file_read, "/p/src/a.zig").decision);
    try testing.expectEqual(policy_module.Decision.ask, decide(&policy, .file_read, "/etc/hosts").decision);
    try testing.expectEqual(policy_module.Decision.ask, decide(&policy, .file_write, "/p/a").decision);
    policy.mode = .read_only;
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/p/a").decision);
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .exec, "git status").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .exec, "make").decision);
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .spawn, "consultant model=a").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .spawn, "worker model=a").decision);
}

test "roles: a worker writes in its worktree and asks before a push" {
    var policy = try Policy.load(testing.allocator, &.{}, .{ .home = "/h", .project = "/p", .workspace = "/p/.ymir/local/worktrees/w", .tmp = "/t" });
    defer policy.deinit();
    policy.role = .worker;
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .file_write, "/p/.ymir/local/worktrees/w/a").decision);
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .file_write, "/t/x").decision);
    const outside = decide(&policy, .file_write, "/p/a");
    try testing.expectEqual(policy_module.Decision.deny, outside.decision);
    try testing.expectEqual(policy_module.Layer.role, outside.layer);
    try testing.expectEqual(policy_module.Decision.ask, decide(&policy, .git, "push.force").decision);
    policy.role = .reviewer;
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .exec, "rm x").decision);
    // A consultant reads only and asks no other consultant.
    policy.role = .consultant;
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .file_write, "/p/.ymir/local/worktrees/w/a").decision);
    try testing.expectEqual(policy_module.Decision.deny, decide(&policy, .spawn, "consultant model=a").decision);
    try testing.expectEqual(policy_module.Decision.allow, decide(&policy, .file_read, "/p/src/a.zig").decision);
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
            var policy = try Policy.load(gpa, &.{ "{\"rules\":[{\"deny\":\"exec git push *\"},{\"allow\":\"file.read src/**\"}]}", "{bad" }, roots);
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
