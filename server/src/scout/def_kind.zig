//! The short kind names of a definition row, shared by the scan and by the in-memory helpers.
//! They name the closed set of outline kinds, which is the same for every grammar.
const std = @import("std");
const DefKind = @import("finder.zig").DefKind;

/// The short kind names of the documentation and the outline kinds that each selects.
pub const DefKindAlias = enum {
    @"fn",
    func,
    @"const",
    @"var",

    pub fn expanded(self: DefKindAlias) []const []const u8 {
        return switch (self) {
            .@"fn", .func => comptime names(&.{ .function, .method, .procedure }),
            // A grammar can declare a constant with its variable node.
            .@"const" => comptime names(&.{ .constant, .variable }),
            .@"var" => comptime names(&.{.variable}),
        };
    }

    fn names(comptime kinds: []const DefKind) []const []const u8 {
        comptime {
            var out: [kinds.len][]const u8 = undefined;
            for (kinds, &out) |kind, *name| name.* = @tagName(kind);
            const final = out;
            return &final;
        }
    }
};

/// Whether `word` names a kind of definition, by its short name or its outline kind.
pub fn is_kind_name(word: []const u8) bool {
    return std.meta.stringToEnum(DefKindAlias, word) != null or
        std.meta.stringToEnum(DefKind, word) != null;
}
/// Whether a row of kind `got` is selected by the kind name `want`: `fn` selects a `function`.
pub fn is_kind_of(got: []const u8, want: []const u8) bool {
    if (std.mem.eql(u8, got, want)) return true;
    const alias = std.meta.stringToEnum(DefKindAlias, want) orelse return false;
    for (alias.expanded()) |kind| {
        if (std.mem.eql(u8, got, kind)) return true;
    }
    return false;
}

test "def kind: a short name selects its kinds and no other kind" {
    const testing = std.testing;
    try testing.expect(is_kind_of("method", "fn"));
    try testing.expect(is_kind_of("procedure", "fn"));
    try testing.expect(is_kind_of("variable", "const"));
    try testing.expect(is_kind_of("task", "task"));
    try testing.expect(!is_kind_of("struct", "const"));
    try testing.expect(!is_kind_of("fn", "function"));
}
