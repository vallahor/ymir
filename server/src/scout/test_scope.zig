//! What a `test_block` filter can say about a set of files, and the glob that selects the tests of
//! a language that has no test form inside a source file.
const TestScope = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const grammars = @import("../syntax/grammars.zig");
const test_blocks = @import("../syntax/test_blocks.zig");

/// Languages of the files whose tests only a path can select.
by_path: std.EnumSet(Language) = .empty,
/// True when a file can hold a test block.
has_form: bool = false,
/// True when a file is no source code, or has no grammar.
has_other: bool = false,

pub const Language = enum {
    go,
    python,
    javascript,
    typescript,
    java,
    kotlin,
    csharp,
    ruby,
    php,
    lua,
    odin,
    c,
    bash,
    swift,
    perl,

    fn label(language: Language) []const u8 {
        return switch (language) {
            .go => "Go",
            .python => "Python",
            .javascript => "JavaScript",
            .typescript => "TypeScript",
            .java => "Java",
            .kotlin => "Kotlin",
            .csharp => "C#",
            .ruby => "Ruby",
            .php => "PHP",
            .lua => "Lua",
            .odin => "Odin",
            .c => "C/C++",
            .bash => "Bash",
            .swift => "Swift",
            .perl => "Perl",
        };
    }

    /// The usual paths of the test files.
    fn test_globs(language: Language) []const []const u8 {
        return switch (language) {
            .go => &.{"*_test.go"},
            .python => &.{ "**/tests/**", "test_*.py", "*_test.py" },
            .javascript => &.{ "*.test.js", "*.spec.js", "**/__tests__/**" },
            .typescript => &.{ "*.test.ts", "*.spec.ts", "**/__tests__/**" },
            .java, .kotlin => &.{"**/src/test/**"},
            .csharp => &.{ "*Test.cs", "*Tests.cs" },
            .ruby => &.{ "*_test.rb", "*_spec.rb" },
            .php => &.{"*Test.php"},
            .lua => &.{ "*_test.lua", "*_spec.lua" },
            .odin => &.{ "*_test.odin", "**/tests/**" },
            .c, .bash => &.{ "**/test/**", "**/tests/**" },
            .swift => &.{"*Tests.swift"},
            .perl => &.{"*.t"},
        };
    }
};

/// What a query does with `test_block`.
pub const Use = enum {
    none,
    /// It shows, groups or sorts by the column, or one branch of `any` filters on it.
    reads,
    /// Each row of the result must pass a condition on the column.
    filters,

    pub fn of_query(query: std.json.ObjectMap) Use {
        const filter: Use = if (query.get("where")) |where| of_filter(where, 0) else .none;
        if (filter != .none) return filter;
        for ([_][]const u8{ "select", "group", "agg", "having", "order", "by", "value" }) |key| {
            if (query.get(key)) |clause| if (names_column(clause, 0)) return .reads;
        }
        return .none;
    }

    fn of_filter(where: std.json.Value, depth: u32) Use {
        if (depth == CLAUSE_DEPTH_MAX) return .none;
        var use: Use = .none;
        switch (where) {
            .array => |list| for (list.items) |item| {
                use = use.max(of_filter(item, depth + 1));
            },
            .object => |map| for (map.keys(), map.values()) |key, value| {
                if (std.mem.eql(u8, key, COLUMN)) return .filters;
                const nested = of_filter(value, depth + 1);
                const is_branch = std.mem.eql(u8, key, "any") or std.mem.eql(u8, key, "or");
                use = use.max(if (is_branch and nested == .filters) .reads else nested);
            },
            else => {},
        }
        return use;
    }

    fn names_column(clause: std.json.Value, depth: u32) bool {
        if (depth == CLAUSE_DEPTH_MAX) return false;
        return switch (clause) {
            .string => |text| std.mem.find(u8, text, COLUMN) != null,
            .array => |list| for (list.items) |item| {
                if (names_column(item, depth + 1)) break true;
            } else false,
            .object => |map| for (map.keys(), map.values()) |key, value| {
                if (std.mem.eql(u8, key, COLUMN) or names_column(value, depth + 1)) break true;
            } else false,
            else => false,
        };
    }

    pub fn max(a: Use, b: Use) Use {
        return if (@backingInt(a) > @backingInt(b)) a else b;
    }
};

pub const COLUMN = "test_block";
/// The clause depth that `Use` reads.
const CLAUSE_DEPTH_MAX: u32 = 16;
/// The end of the footer for files that no syntax tree describes.
pub const NOT_KNOWN = "test_block is not known";
/// The end of the footer for files that no grammar reads.
pub const NO_GRAMMAR = "test_block is false for their rows";

pub fn add(scope: *TestScope, path: []const u8) void {
    const known = grammars.known_of_path(path) orelse {
        scope.has_other = true;
        return;
    };
    if (known == .builtin and test_blocks.form_of(known.builtin) != null) {
        scope.has_form = true;
        return;
    }
    const language: Language = switch (known) {
        .builtin => |builtin| switch (builtin) {
            .lua => .lua,
            .go => .go,
            .cpp, .c => .c,
            .java => .java,
            .csharp => .csharp,
            .ruby => .ruby,
            .php => .php,
            .odin => .odin,
            .javascript => .javascript,
            .typescript, .tsx => .typescript,
            .python => .python,
            .bash => .bash,
            // Zig and Rust have a form, so the lines above took them.
            .zig, .rust, .yaml, .json, .markdown, .toml, .html, .css, .dockerfile, .make => {
                scope.has_other = true;
                return;
            },
            .gitignore, .gitattributes, .gitconfig => {
                scope.has_other = true;
                return;
            },
        },
        .download => |download| switch (download) {
            .perl => .perl,
            .kotlin => .kotlin,
            .swift => .swift,
        },
    };
    scope.by_path.insert(language);
}

/// True when no file of the set can hold a test block, and one of them is source code.
pub fn is_path_only(scope: TestScope) bool {
    return !scope.has_form and scope.by_path.count() > 0;
}

/// The refusal of a `test_block` filter on files that never hold one. Asserts `is_path_only`.
pub fn refusal(scope: TestScope, arena: Allocator) Allocator.Error![]const u8 {
    std.debug.assert(scope.is_path_only());
    return arena.print(
        "test_block: {s} has no test form inside a source file, so test_block selects nothing " ++
            "here. Next step: select by path, {s}",
        .{ try scope.names(arena), try scope.glob_forms(arena) },
    );
}

/// The footer for a set where some files cannot hold a test block; null when a file can hold one
/// and no other file is source code.
pub fn note(scope: TestScope, arena: Allocator) Allocator.Error!?[]const u8 {
    if (scope.by_path.count() == 0) {
        if (scope.has_form or !scope.has_other) return null;
        return "test_block is false for each row: no file here has a test form in a syntax tree";
    }
    return try arena.print(
        "test_block is false for each {s} row, also in a test file: select those by path, {s}",
        .{ try scope.names(arena), try scope.glob_forms(arena) },
    );
}

fn names(scope: TestScope, arena: Allocator) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var languages = scope.by_path.iterator();
    while (languages.next()) |language| {
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, language.label());
    }
    return out.items;
}

/// `glob="*_test.go" (only tests) or glob="!*_test.go" (without tests)`.
fn glob_forms(scope: TestScope, arena: Allocator) Allocator.Error![]const u8 {
    var only: std.ArrayList([]const u8) = .empty;
    var languages = scope.by_path.iterator();
    while (languages.next()) |language| {
        for (language.test_globs()) |glob| {
            const is_known = for (only.items) |known| {
                if (std.mem.eql(u8, known, glob)) break true;
            } else false;
            if (!is_known) try only.append(arena, glob);
        }
    }
    return arena.print("glob=\"{s}\" (only tests) or glob=\"!{s}\" (without tests)", .{
        try std.mem.join(arena, ",", only.items),
        try std.mem.join(arena, ",!", only.items),
    });
}

/// Columns that rows had before, each with the form that replaces it.
pub const RemovedColumn = enum {
    in_test,
    @"pub",

    pub fn of(name: []const u8) ?RemovedColumn {
        return std.meta.stringToEnum(RemovedColumn, name);
    }

    /// `has_test_block`: the rows have the `test_block` column.
    pub fn next_step(column: RemovedColumn, has_test_block: bool) []const u8 {
        return switch (column) {
            .in_test => if (has_test_block)
                "in_test is not a column. Test files: glob=\"!*_test.go\" (without) or " ++
                    "glob=\"*_test.go\" (only); tests inside a Zig or Rust file: " ++
                    "where{test_block=false} or where{test_block=true}"
            else
                "in_test is not a column. Test files: glob=\"!*_test.go\" (without) or " ++
                    "glob=\"*_test.go\" (only)",
            .@"pub" => "pub is not a column. On the defs of symbols{}: " ++
                "where{text={match=[=r[^\\s*(pub|export)\\b]=r]}}",
        };
    }
};

test "a set of files names the glob of each language without a test block" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var scope: TestScope = .{};
    scope.add("README.md");
    try std.testing.expect(!scope.is_path_only());
    try std.testing.expectEqualStrings(
        "test_block is false for each row: no file here has a test form in a syntax tree",
        (try scope.note(arena)).?,
    );
    scope.add("cmd/main.go");
    try std.testing.expect(scope.is_path_only());
    try std.testing.expectEqualStrings(
        "test_block: Go has no test form inside a source file, so test_block selects nothing " ++
            "here. Next step: select by path, glob=\"*_test.go\" (only tests) or " ++
            "glob=\"!*_test.go\" (without tests)",
        try scope.refusal(arena),
    );
    scope.add("src/lib.rs");
    scope.add("django/db/models.py");
    try std.testing.expect(!scope.is_path_only());
    try std.testing.expectEqualStrings(
        "test_block is false for each Go, Python row, also in a test file: select those by " ++
            "path, glob=\"*_test.go,**/tests/**,test_*.py,*_test.py\" (only tests) or " ++
            "glob=\"!*_test.go,!**/tests/**,!test_*.py,!*_test.py\" (without tests)",
        (try scope.note(arena)).?,
    );
}
