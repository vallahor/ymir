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
    // 7 limit (n), 25 dir (cwd), 9 paths (path), 3 ref (rev), 5 rev (ref),
    // 4 onto/source (ref/rev on rebase/restore), 3 abort, 1 ff_only, 2 skip.
    try testing.expectEqual(59, taken);
    try testing.expectEqual(Alias.Target{ .value = .limit }, Alias.n.target(.log).?);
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
