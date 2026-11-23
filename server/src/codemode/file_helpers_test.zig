//! replace_all and edit_files against fake files: the changes, the counts and the writes.
const std = @import("std");
const testing = std.testing;
const helpers = @import("file_helpers.zig");

const Allocator = std.mem.Allocator;

/// Files in memory: reads give the text, find gives every path that holds the pattern's
/// suffix after "*", writes are kept in order.
const Fake = struct {
    paths: []const []const u8,
    texts: []const []const u8,
    written: std.ArrayList([]const u8) = .empty,
    contents: std.ArrayList([]const u8) = .empty,
    arena: Allocator,

    const VTABLE: helpers.Files.VTable = .{ .read = read, .find = find, .write = write };

    fn files(fake: *Fake) helpers.Files {
        return .{ .context = fake, .vtable = &VTABLE };
    }

    fn read(context: *anyopaque, _: Allocator, path: []const u8) helpers.Failure!helpers.Read {
        const fake: *Fake = @ptrCast(@alignCast(context));
        for (fake.paths, fake.texts) |p, t| {
            if (!std.mem.eql(u8, p, path)) continue;
            if (std.mem.findScalar(u8, t, 0) != null) return .{ .binary = true };
            return .{ .content = t };
        }
        return .{ .err = "no such file" };
    }

    fn find(
        context: *anyopaque,
        arena: Allocator,
        pattern: []const u8,
        _: u32,
    ) helpers.Failure!helpers.Found {
        const fake: *Fake = @ptrCast(@alignCast(context));
        const suffix = pattern[(std.mem.findScalarLast(u8, pattern, '*') orelse 0) + 1 ..];
        var list: std.ArrayList([]const u8) = .empty;
        for (fake.paths) |p| {
            if (std.mem.endsWith(u8, p, suffix)) try list.append(arena, p);
        }
        return .{ .paths = list.items };
    }

    fn write(
        context: *anyopaque,
        _: Allocator,
        path: []const u8,
        content: []const u8,
    ) helpers.Failure![]const u8 {
        const fake: *Fake = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, path, "locked.zig")) return "write refused";
        try fake.written.append(fake.arena, path);
        try fake.contents.append(fake.arena, content);
        return "";
    }
};

fn args(arena: Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

test "file helpers: replace_all by glob, literal and regex with $1, expect and dry run" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var fake: Fake = .{
        .arena = arena,
        .paths = &.{ "a.zig", "b.zig", "c.md" },
        .texts = &.{ "old(1)\nold(2)\n", "keep\n", "old\n" },
    };
    var out = try helpers.replace_all(
        arena,
        fake.files(),
        try args(arena, "{\"find\":\"old(\",\"with\":\"new(\",\"glob\":\"*.zig\"}"),
    );
    try testing.expect(!out.failed);
    try testing.expectEqualStrings(
        "2 replacements in 1 files\na.zig: 2 (line 1: old(1))",
        out.text,
    );
    try testing.expectEqualStrings("a.zig", fake.written.items[0]);
    try testing.expectEqualStrings("new(1)\nnew(2)\n", fake.contents.items[0]);
    try testing.expect(std.mem.find(u8, out.details_json, "\"total\":2") != null);
    out = try helpers.replace_all(
        arena,
        fake.files(),
        try args(
            arena,
            "{\"find\":\"old\\\\((\\\\d)\\\\)\",\"with\":\"x$1\",\"regex\":true,\"paths\":[\"a.z" ++
                "ig\"],\"dry\":true}",
        ),
    );
    try testing.expect(!out.failed);
    try testing.expectEqualStrings(
        "dry run: 2 replacements in 1 files\na.zig: 2 (line 1: old(1))",
        out.text,
    );
    try testing.expectEqual(@as(usize, 1), fake.written.items.len);
    out = try helpers.replace_all(
        arena,
        fake.files(),
        try args(
            arena,
            "{\"find\":\"old\",\"with\":\"new\",\"paths\":[\"a.zig\",\"c.md\"],\"expect\":2}",
        ),
    );
    try testing.expect(out.failed);
    try testing.expect(
        std.mem.startsWith(
            u8,
            out.text,
            "replace_all: expected 2 replacements, found 3 replacements in 2 files",
        ),
    );
    try testing.expect(std.mem.endsWith(u8, out.text, "No file was written."));
    try testing.expectEqual(@as(usize, 1), fake.written.items.len);
}

test "file helpers: replace_all refuses bad fields, kinds, captures and paths outside the project" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var fake: Fake = .{ .arena = arena, .paths = &.{"a.zig"}, .texts = &.{"a\n"} };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{\"find\":\"a\",\"with\":\"b\"}", helpers.REPLACE_USAGE },
        .{
            "{\"find\":\"a\",\"with\":\"b\",\"paths\":[\"a.zig\"],\"bogus\":1}",
            "replace_all: unknown field bogus; ",
        },
        .{
            "{\"find\":\"a\",\"with\":\"b\",\"paths\":[\"a.zig\"],\"kinds\":[\"prose\"]}",
            "replace_all: unknown kind prose; ",
        },
        .{
            "{\"find\":\"a\",\"with\":\"${x}\",\"regex\":true,\"paths\":[\"a.zig\"]}",
            "replace_all: with has ${x}: a capture is",
        },
        .{
            "{\"find\":\"a\",\"with\":\"$2\",\"regex\":true,\"paths\":[\"a.zig\"]}",
            "replace_all: invalid capture index %2 in replacement string",
        },
        .{
            "{\"find\":\"a\",\"with\":\"b\",\"paths\":[\"../x.zig\"]}",
            "replace_all: ../x.zig is outside the project",
        },
        .{
            "{\"find\":\"a\",\"with\":\"b\",\"paths\":[\"/etc/x\"]}",
            "replace_all: /etc/x is outside the project",
        },
        .{
            "{\"find\":\"a\",\"with\":\"b\",\"paths\":[\"gone.zig\"]}",
            "replace_all: no such file",
        },
    };
    for (cases) |case| {
        const out = try helpers.replace_all(arena, fake.files(), try args(arena, case[0]));
        try testing.expect(out.failed);
        try testing.expectStringStartsWith(out.text, case[1]);
    }
    try testing.expectEqual(@as(usize, 0), fake.written.items.len);
}

test "file helpers: replace_all kinds keep code, comment or string matches" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const text = "const x = name; // name\nconst s = \"name\";\n";
    var fake: Fake = .{ .arena = arena, .paths = &.{"a.zig"}, .texts = &.{text} };
    var out = try helpers.replace_all(
        arena,
        fake.files(),
        try args(
            arena,
            "{\"find\":\"name\",\"with\":\"id\",\"paths\":[\"a.zig\"],\"kinds\":[\"code\"]}",
        ),
    );
    try testing.expect(!out.failed);
    try testing.expectEqualStrings(
        "const x = id; // name\nconst s = \"name\";\n",
        fake.contents.items[0],
    );
    try testing.expect(
        std.mem.find(u8, out.text, "skipped by kind: 2 (comment 1, string 1)") != null,
    );
    out = try helpers.replace_all(
        arena,
        fake.files(),
        try args(
            arena,
            "{\"find\":\"name\",\"with\":\"id\",\"paths\":[\"a.zig\"],\"kinds\":[\"comment\",\"s" ++
                "tring\"]}",
        ),
    );
    try testing.expectEqualStrings(
        "const x = name; // id\nconst s = \"id\";\n",
        fake.contents.items[1],
    );
    // A binary file is left as it is.
    var binary: Fake = .{ .arena = arena, .paths = &.{"b.bin"}, .texts = &.{"name\x00"} };
    out = try helpers.replace_all(
        arena,
        binary.files(),
        try args(arena, "{\"find\":\"name\",\"with\":\"id\",\"paths\":[\"b.bin\"]}"),
    );
    try testing.expectEqualStrings("0 replacements in 0 files", out.text);
}

test "file helpers: replace_all refuses a file over the whole read limit" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const big = try arena.alloc(u8, helpers.READ_WHOLE_MAX + 1);
    @memset(big, 'x');
    var fake: Fake = .{ .arena = arena, .paths = &.{"big.txt"}, .texts = &.{big} };
    const out = try helpers.replace_all(
        arena,
        fake.files(),
        try args(arena, "{\"find\":\"x\",\"with\":\"y\",\"paths\":[\"big.txt\"]}"),
    );
    try testing.expect(out.failed);
    try testing.expectEqualStrings(
        "replace_all: big.txt is 1048577 bytes: over the 1048576 limit of a whole read; page it " ++
            "with tools.read{path=..., offset=N}",
        out.text,
    );
    try testing.expectEqual(@as(usize, 0), fake.written.items.len);
}

test "file helpers: edit_files replaces, inserts after an import once and deletes lines" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var fake: Fake = .{
        .arena = arena,
        .paths = &.{ "a.ts", "b.ts", "c.ts" },
        .texts = &.{
            "import x from 'x';\nimport old from 'old';\nold(1);\n",
            "import y from 'y';\nimport n from 'new';\nold(2);\n",
            "nothing here\n",
        },
    };
    const out = try helpers.edit_files(arena, fake.files(), try args(arena,
        \\{"glob":"*.ts","steps":[{"find":"old(","with":"fresh("},{"insert":"import n from 'new';","after":"^import ","last":true},{"delete":"^import old"}]}
    ));
    try testing.expect(!out.failed);
    try testing.expectEqual(@as(usize, 2), fake.written.items.len);
    try testing.expectEqualStrings(
        "import x from 'x';\nimport n from 'new';\nfresh(1);\n",
        fake.contents.items[0],
    );
    try testing.expectEqualStrings(
        "import y from 'y';\nimport n from 'new';\nfresh(2);\n",
        fake.contents.items[1],
    );
    try testing.expect(
        std.mem.startsWith(
            u8,
            out.text,
            "2 replacements, 1 inserts and 1 deleted lines in 2 files",
        ),
    );
    try testing.expect(std.mem.find(u8, out.text, "insert already there: 1 files: b.ts") != null);
    try testing.expect(std.mem.find(u8, out.details_json, "\"steps\":[2,1,1]") != null);
}

test "file helpers: edit_files keeps CRLF, marks a missing anchor and names a failed write" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var fake: Fake = .{
        .arena = arena,
        .paths = &.{ "a.zig", "b.zig" },
        .texts = &.{ "one\r\ntwo\r\n", "two\n" },
    };
    var out = try helpers.edit_files(arena, fake.files(), try args(arena,
        \\{"paths":["a.zig","./a.zig"],"steps":[{"insert":"zero","before":"^one"}]}
    ));
    try testing.expect(!out.failed);
    try testing.expectEqualStrings("zero\r\none\r\ntwo\r\n", fake.contents.items[0]);
    out = try helpers.edit_files(arena, fake.files(), try args(arena,
        \\{"paths":["b.zig"],"steps":[{"insert":"zero","before":"^one"}]}
    ));
    try testing.expect(
        std.mem.find(u8, out.text, "no anchor (file not changed): 1 files: b.zig") != null,
    );
    try testing.expect(std.mem.find(u8, out.details_json, "\"missing\":[\"b.zig\"]") != null);
    var locked: Fake = .{
        .arena = arena,
        .paths = &.{ "a.zig", "locked.zig" },
        .texts = &.{ "x\n", "x\n" },
    };
    out = try helpers.edit_files(arena, locked.files(), try args(arena,
        \\{"paths":["a.zig","locked.zig"],"steps":[{"find":"x","with":"y"}]}
    ));
    try testing.expect(out.failed);
    try testing.expectEqualStrings(
        "edit_files: write refused\nwritten: a.zig; not written: locked.zig",
        out.text,
    );
    out = try helpers.edit_files(arena, locked.files(), try args(arena,
        \\{"paths":["a.zig"],"steps":[{"find":"x","insert":"y"}]}
    ));
    try testing.expect(
        std.mem.startsWith(
            u8,
            out.text,
            "edit_files: step 1 takes find (a replacement), insert or delete, one of them",
        ),
    );
}

test "file helpers: edit_files runs the description's Refactor example: a regex in code only" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var fake: Fake = .{
        .arena = arena,
        .paths = &.{ "src/r.c", "src/s.c" },
        .texts = &.{
            "#include <stdio.h>\n#include <stddef.h>\n// old_name stays in comments\n" ++
                "int old_name(void);\nint use(void) { return old_name(); }\n",
            "#include <stdio.h>\nint s(void) { return old_name(); }\n",
        },
    };
    const out = try helpers.edit_files(arena, fake.files(), try args(arena,
        \\{"glob":"src/**/*.c","steps":[
        \\{"find":"\\bold_name\\b","with":"new_name","regex":true,"kinds":["code"]},
        \\{"insert":"#include <new.h>","after":"^[#]include ","last":true}]}
    ));
    try testing.expect(!out.failed);
    try testing.expectStringStartsWith(out.text, "3 replacements, 2 inserts and 0 deleted lines " ++
        "in 2 files\nskipped by kind: 1 (comment 1)");
    // The new header goes after the last include, before the comment and the declarations; the
    // name in the comment stays. "[#]" is a literal "#": a bare "#" starts a regex comment.
    try testing.expectEqualStrings("#include <stdio.h>\n#include <stddef.h>\n#include <new.h>\n" ++
        "// old_name stays in comments\nint new_name(void);\n" ++
        "int use(void) { return new_name(); }\n", fake.contents.items[0]);
    try testing.expectEqualStrings("#include <stdio.h>\n#include <new.h>\n" ++
        "int s(void) { return new_name(); }\n", fake.contents.items[1]);
}

test "file helpers: a statement end counts brackets; has_line takes whole lines only" {
    try testing.expectEqual(@as(?usize, 10), helpers.statement_end("f(a,\n  b)\nx\n", 0));
    try testing.expectEqual(@as(?usize, null), helpers.statement_end("f(a,\n", 0));
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.expect(try helpers.has_line(state.allocator(), "a\nb\n", "b\n"));
    try testing.expect(!try helpers.has_line(state.allocator(), "a\nbb\n", "b\n"));
}
