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
    // 7 verbs with limit, 3 with ref, 5 with rev, 3 with an abort mode.
    try testing.expectEqual(18, taken);
    try testing.expectEqual(Alias.Target{ .value = .limit }, Alias.n.target(.log).?);
    try testing.expectEqual(Alias.Target{ .value = .ref }, Alias.rev.target(.rev_parse).?);
    try testing.expectEqual(Alias.Target{ .value = .rev }, Alias.ref.target(.show).?);
    try testing.expectEqual(Alias.Target.mode, Alias.abort.target(.merge).?);
    // A verb with neither a count nor a commit takes none of them.
    for (std.enums.values(Alias)) |alias| try testing.expectEqual(null, alias.target(.status));
    // Each mode that the flag names is a mode of its verb.
    try testing.expect(std.meta.stringToEnum(ops.MergeMode, @tagName(Alias.abort)) != null);
    try testing.expect(std.meta.stringToEnum(ops.CherryPickMode, @tagName(Alias.abort)) != null);
    try testing.expect(std.meta.stringToEnum(ops.RebaseMode, @tagName(Alias.abort)) != null);
}
