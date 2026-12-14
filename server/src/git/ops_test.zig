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
    // 1 names (name_only), 4 message (m), 1 grep (search), 2 since/until (after/before) -> 86.
    try testing.expectEqual(86, taken);
    try testing.expectEqual(Alias.Target{ .value = .limit }, Alias.n.target(.log).?);
    try testing.expectEqual(Alias.Target{ .value = .grep }, Alias.search.target(.log).?);
    try testing.expectEqual(Alias.Target{ .value = .staged }, Alias.cached.target(.diff).?);
    try testing.expectEqual(Alias.Target{ .value = .message }, Alias.m.target(.commit).?);
    try testing.expectEqual(Alias.Target{ .value = .ref }, Alias.rev.target(.rev_parse).?);
    try testing.expectEqual(Alias.Target{ .value = .rev }, Alias.ref.target(.show).?);
    try testing.expectEqual(Alias.Target{ .value = .dir }, Alias.cwd.target(.status).?);
    try testing.expectEqual(Alias.Target{ .value = .paths }, Alias.path.target(.status).?);
    try testing.expectEqual(Alias.Target.mode, Alias.abort.target(.merge).?);
    try testing.expectEqual(Alias.Target.mode, Alias.ff_only.target(.merge).?);
    try testing.expectEqual(Alias.Target.mode, Alias.skip.target(.rebase).?);
    // A verb with neither a count, commit, nor mode takes only cwd and path.
    for ([_]Alias{ .n, .rev, .ref, .abort, .ff_only, .skip }) |alias| {
        try testing.expectEqual(null, alias.target(.status));
    }
    // Each mode that the flag names is a mode of its verb.
    try testing.expect(std.meta.stringToEnum(ops.MergeMode, @tagName(Alias.abort)) != null);
    try testing.expect(std.meta.stringToEnum(ops.MergeMode, @tagName(Alias.ff_only)) != null);
    try testing.expect(std.meta.stringToEnum(ops.CherryPickMode, @tagName(Alias.abort)) != null);
    try testing.expect(std.meta.stringToEnum(ops.CherryPickMode, @tagName(Alias.skip)) != null);
    try testing.expect(std.meta.stringToEnum(ops.RebaseMode, @tagName(Alias.abort)) != null);
    try testing.expect(std.meta.stringToEnum(ops.RebaseMode, @tagName(Alias.skip)) != null);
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
