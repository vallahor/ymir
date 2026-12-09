//! replace_all and edit_files against fake files: the changes, the counts and the writes.
const std = @import("std");
const testing = std.testing;
const helpers = @import("file_helpers.zig");

const Allocator = std.mem.Allocator;

/// Files in memory: reads give the text, find gives every path that holds the pattern's
/// suffix after "*", writes are kept in order.
const QidEntry = struct { id: []const u8, paths: []const []const u8 };

const Fake = struct {
    paths: []const []const u8,
    texts: []const []const u8,
    written: std.ArrayList([]const u8) = .empty,
    contents: std.ArrayList([]const u8) = .empty,
    claimed: std.ArrayList([]const u8) = .empty,
    auto_claimed: std.ArrayList([]const u8) = .empty,
    qids: []const QidEntry = &.{},
    claim_err: []const u8 = "",
    auto_claim_err: []const u8 = "",
    arena: Allocator,

    const VTABLE: helpers.Files.VTable = .{ .read = read, .find = find, .write = write };
    const UNIFIED_VTABLE: helpers.Files.VTable = .{
        .read = read,
        .find = find,
        .claim = claim,
        .write = write,
        .resolve_qid = resolve_qid,
        .auto_claim = auto_claim,
    };
    const CLAIM_FALLBACK_VTABLE: helpers.Files.VTable = .{
        .read = read,
        .find = find,
        .claim = claim,
        .write = write,
        .resolve_qid = resolve_qid,
    };

    fn files(fake: *Fake) helpers.Files {
        return .{ .context = fake, .vtable = &VTABLE };
    }

    fn unified_files(fake: *Fake) helpers.Files {
        return .{ .context = fake, .vtable = &UNIFIED_VTABLE };
    }

    fn claim_fallback_files(fake: *Fake) helpers.Files {
        return .{ .context = fake, .vtable = &CLAIM_FALLBACK_VTABLE };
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

    fn claim(
        context: *anyopaque,
        _: Allocator,
        paths: []const []const u8,
    ) helpers.Failure![]const u8 {
        const fake: *Fake = @ptrCast(@alignCast(context));
        if (fake.claim_err.len > 0) return fake.claim_err;
        for (paths) |p| try fake.claimed.append(fake.arena, p);
        return "";
    }

    fn auto_claim(
        context: *anyopaque,
        _: Allocator,
        paths: []const []const u8,
    ) helpers.Failure![]const u8 {
        const fake: *Fake = @ptrCast(@alignCast(context));
        if (fake.auto_claim_err.len > 0) return fake.auto_claim_err;
        for (paths) |p| try fake.auto_claimed.append(fake.arena, p);
        return "";
    }

    fn resolve_qid(
        context: *anyopaque,
        _: Allocator,
        qid: []const u8,
    ) helpers.Failure!helpers.QidLookup {
        const fake: *Fake = @ptrCast(@alignCast(context));
        for (fake.qids) |entry| {
            if (std.mem.eql(u8, entry.id, qid)) return .{ .found = entry.paths };
        }
        return .unknown;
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

test "unified_edit: exact mode supports old/new, oldText/newText, ordered edits and dry run" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Concise old/new aliases
    var fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/a.zig"},
        .texts = &.{"const a = 1;\nconst b = 2;\n"},
    };
    const out1 = try helpers.edit(
        arena,
        fake.unified_files(),
        try args(arena, "{\"path\":\"src/a.zig\",\"old\":\"a = 1\",\"new\":\"a = 10\"}"),
    );
    try testing.expect(!out1.failed);
    try testing.expectEqual(@as(usize, 1), fake.written.items.len);
    try testing.expectEqualStrings("const a = 10;\nconst b = 2;\n", fake.contents.items[0]);
    const parsed1 = try std.json.parseFromSliceLeaky(
        helpers.UnifiedEditResult,
        arena,
        out1.details_json,
        .{},
    );
    try testing.expect(parsed1.ok);
    try testing.expectEqual(@as(?helpers.EditMode, .exact), parsed1.mode);
    try testing.expectEqual(@as(u32, 1), parsed1.files_changed);
    try testing.expectEqual(@as(u32, 1), parsed1.edits_applied);
    try testing.expect(parsed1.written);
    try testing.expectEqual(@as(usize, 1), parsed1.changed_paths.len);
    try testing.expectEqualStrings("src/a.zig", parsed1.changed_paths[0]);

    // Classic oldText/newText aliases
    var fake2: Fake = .{
        .arena = arena,
        .paths = &.{"src/a.zig"},
        .texts = &.{"const a = 1;\n"},
    };
    const res2 = try helpers.edit_structured(
        arena,
        fake2.unified_files(),
        try args(arena, "{\"path\":\"src/a.zig\",\"oldText\":\"a = 1\",\"newText\":\"a = 9\"}"),
    );
    try testing.expect(res2.ok);
    try testing.expectEqualStrings("const a = 9;\n", fake2.contents.items[0]);

    // Ordered multi-edit where edit 2 depends on edit 1, mixing old/new and oldText/newText
    var fake3: Fake = .{
        .arena = arena,
        .paths = &.{"src/a.zig"},
        .texts = &.{"alpha\nbeta\n"},
    };
    const res3 = try helpers.edit_structured(
        arena,
        fake3.unified_files(),
        try args(
            arena,
            "{\"path\":\"src/a.zig\",\"edits\":[" ++
                "{\"old\":\"alpha\",\"new\":\"ALPHA\"}," ++
                "{\"oldText\":\"ALPHA\\nbeta\",\"newText\":\"ALPHA\\nBETA\"}]}",
        ),
    );
    try testing.expect(res3.ok);
    try testing.expectEqual(@as(u32, 1), res3.files_changed);
    try testing.expectEqual(@as(u32, 2), res3.edits_applied);
    try testing.expectEqual(@as(usize, 1), fake3.written.items.len);
    try testing.expectEqualStrings("ALPHA\nBETA\n", fake3.contents.items[0]);

    // Dry run validates without writing
    var fake4: Fake = .{
        .arena = arena,
        .paths = &.{"src/a.zig"},
        .texts = &.{"const x = 1;\n"},
    };
    const res4 = try helpers.edit_structured(
        arena,
        fake4.unified_files(),
        try args(arena, "{\"path\":\"src/a.zig\",\"old\":\"1\",\"new\":\"2\",\"dry\":true}"),
    );
    try testing.expect(res4.ok);
    try testing.expect(!res4.written);
    try testing.expectEqual(@as(usize, 0), fake4.written.items.len);
    try testing.expectStringStartsWith(res4.text, "dry run: ");
}

test "unified_edit: replace mode supports glob, paths, qid handles, regex and Tree-sitter kinds" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Multi-file glob with regex and capture group
    var fake: Fake = .{
        .arena = arena,
        .paths = &.{ "src/a.zig", "src/b.zig", "docs/readme.md" },
        .texts = &.{
            "const x = old_fn(1);\n// old_fn(2)\nconst s = \"old_fn(3)\";\n",
            "const y = old_fn(4);\n",
            "old_fn(5)\n",
        },
    };
    const res_glob = try helpers.edit_structured(
        arena,
        fake.unified_files(),
        try args(
            arena,
            "{\"glob\":\"src/**/*.zig\",\"find\":\"old_fn\\\\((\\\\d+)\\\\)\"," ++
                "\"with\":\"new_fn($1)\",\"regex\":true,\"kinds\":[\"code\"]}",
        ),
    );
    try testing.expect(res_glob.ok);
    try testing.expectEqual(@as(?helpers.EditMode, .replace), res_glob.mode);
    try testing.expectEqual(@as(u32, 2), res_glob.files_changed);
    try testing.expectEqual(@as(u32, 2), res_glob.edits_applied);
    try testing.expectEqual(@as(usize, 2), res_glob.changed_paths.len);
    try testing.expectEqualStrings("src/a.zig", res_glob.changed_paths[0]);
    try testing.expectEqualStrings("src/b.zig", res_glob.changed_paths[1]);
    try testing.expectEqualStrings(
        "const x = new_fn(1);\n// old_fn(2)\nconst s = \"old_fn(3)\";\n",
        fake.contents.items[0],
    );
    try testing.expectEqualStrings("const y = new_fn(4);\n", fake.contents.items[1]);
    try testing.expect(
        std.mem.find(u8, res_glob.text, "skipped by kind: 2 (comment 1, string 1)") != null,
    );

    // Explicit paths={...} list with Tree-sitter multi-line C block comment + Zig multiline string
    var ts_fake: Fake = .{
        .arena = arena,
        .paths = &.{ "src/mod.c", "src/msg.zig" },
        .texts = &.{
            "/* block comment start\nold_sym inside block\n*/\nint v = old_sym;\n",
            "const s =\n    \\\\old_sym in multiline\n;\nconst c = old_sym;\n",
        },
    };
    const res_ts = try helpers.edit_structured(
        arena,
        ts_fake.unified_files(),
        try args(
            arena,
            "{\"paths\":[\"src/mod.c\",\"src/msg.zig\"]," ++
                "\"find\":\"\\\\bold_sym\\\\b\",\"with\":\"new_sym\"," ++
                "\"regex\":true,\"kinds\":[\"code\"]}",
        ),
    );
    try testing.expect(res_ts.ok);
    try testing.expectEqual(@as(u32, 2), res_ts.files_changed);
    try testing.expectEqual(@as(u32, 2), res_ts.edits_applied);
    try testing.expectEqualStrings(
        "/* block comment start\nold_sym inside block\n*/\nint v = new_sym;\n",
        ts_fake.contents.items[0],
    );
    try testing.expectEqualStrings(
        "const s =\n    \\\\old_sym in multiline\n;\nconst c = new_sym;\n",
        ts_fake.contents.items[1],
    );

    // Query qid handle resolution via paths="q1" and qid="q1"
    var qid_fake: Fake = .{
        .arena = arena,
        .paths = &.{ "src/hit.zig", "src/other.zig" },
        .texts = &.{ "const k = foo;\n", "const k = foo;\n" },
        .qids = &.{.{ .id = "q1", .paths = &.{"src/hit.zig"} }},
    };
    const res_qid = try helpers.edit_structured(
        arena,
        qid_fake.unified_files(),
        try args(arena, "{\"paths\":\"q1\",\"find\":\"foo\",\"with\":\"bar\"}"),
    );
    try testing.expect(res_qid.ok);
    try testing.expectEqual(@as(u32, 1), res_qid.files_changed);
    try testing.expectEqualStrings("src/hit.zig", res_qid.changed_paths[0]);
    try testing.expectEqualStrings("const k = bar;\n", qid_fake.contents.items[0]);

    // Explicit qid="q1" field
    var qid_fake2: Fake = .{
        .arena = arena,
        .paths = &.{"src/hit.zig"},
        .texts = &.{"const k = foo;\n"},
        .qids = &.{.{ .id = "q1", .paths = &.{"src/hit.zig"} }},
    };
    const res_qid2 = try helpers.edit_structured(
        arena,
        qid_fake2.unified_files(),
        try args(arena, "{\"qid\":\"q1\",\"find\":\"foo\",\"with\":\"baz\"}"),
    );
    try testing.expect(res_qid2.ok);
    try testing.expectEqualStrings("const k = baz;\n", qid_fake2.contents.items[0]);
}

test "unified_edit: steps mode runs find with Tree-sitter kinds, insert and delete" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var fake: Fake = .{
        .arena = arena,
        .paths = &.{ "src/r.c", "src/s.c" },
        .texts = &.{
            "#include <stdio.h>\r\n#include <old.h>\r\n/*\r\nold_api()\r\n*/\r\n" ++
                "int f(void) { return old_api(); }\r\n",
            "#include <stdio.h>\nint g(void) { return 0; }\n",
        },
    };
    const out = try helpers.edit(arena, fake.unified_files(), try args(arena,
        \\{"glob":"src/**/*.c","expect":1,"steps":[
        \\{"find":"\\bold_api\\b","with":"new_api","regex":true,"kinds":["code"]},
        \\{"insert":"#include <new.h>","after":"^[#]include ","last":true},
        \\{"delete":"^[#]include <old\\.h>$"}]}
    ));
    try testing.expect(!out.failed);
    const parsed = try std.json.parseFromSliceLeaky(
        helpers.UnifiedEditResult,
        arena,
        out.details_json,
        .{},
    );
    try testing.expect(parsed.ok);
    try testing.expectEqual(@as(?helpers.EditMode, .steps), parsed.mode);
    try testing.expectEqual(@as(u32, 1), parsed.files_changed);
    try testing.expectEqual(@as(u32, 3), parsed.edits_applied);
    try testing.expectEqual(@as(usize, 1), parsed.changed_paths.len);
    try testing.expectEqualStrings("src/r.c", parsed.changed_paths[0]);
    try testing.expectEqualStrings(
        "#include <stdio.h>\r\n#include <new.h>\r\n/*\r\nold_api()\r\n*/\r\n" ++
            "int f(void) { return new_api(); }\r\n",
        fake.contents.items[0],
    );
}

test "unified_edit: auto_claim and claim callbacks guard writes cleanly" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // auto_claim receives target paths before write
    var ok_fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/a.zig"},
        .texts = &.{"const v = 1;\n"},
    };
    const res_ok = try helpers.edit_structured(
        arena,
        ok_fake.unified_files(),
        try args(arena, "{\"path\":\"src/a.zig\",\"old\":\"1\",\"new\":\"2\"}"),
    );
    try testing.expect(res_ok.ok);
    try testing.expectEqual(@as(usize, 1), ok_fake.auto_claimed.items.len);
    try testing.expectEqualStrings("src/a.zig", ok_fake.auto_claimed.items[0]);
    try testing.expectEqual(@as(usize, 1), ok_fake.written.items.len);

    // auto_claim refusal blocks write atomically
    var denied_fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/a.zig"},
        .texts = &.{"const v = 1;\n"},
        .auto_claim_err = "owned by lane 2",
    };
    const res_denied = try helpers.edit_structured(
        arena,
        denied_fake.unified_files(),
        try args(arena, "{\"path\":\"src/a.zig\",\"old\":\"1\",\"new\":\"2\"}"),
    );
    try testing.expect(!res_denied.ok);
    try testing.expect(std.mem.find(u8, res_denied.text, "Error:") != null);
    try testing.expect(std.mem.find(u8, res_denied.text, "owned by lane 2") != null);
    try testing.expect(std.mem.find(u8, res_denied.text, "Next step:") != null);
    try testing.expectEqual(@as(usize, 0), denied_fake.written.items.len);

    // Falls back to claim when auto_claim is null
    var fallback_fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/a.zig"},
        .texts = &.{"const v = 1;\n"},
    };
    const res_fb = try helpers.edit_structured(
        arena,
        fallback_fake.claim_fallback_files(),
        try args(arena, "{\"paths\":[\"src/a.zig\"],\"find\":\"1\",\"with\":\"2\"}"),
    );
    try testing.expect(res_fb.ok);
    try testing.expectEqual(@as(usize, 1), fallback_fake.claimed.items.len);
    try testing.expectEqualStrings("src/a.zig", fallback_fake.claimed.items[0]);
}

test "unified_edit: negative cases and atomic rollback write no files" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // 1. Ambiguous multi-match reports line numbers and Next step; near disambiguates
    var amb_fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/dup.zig"},
        .texts = &.{"const a = dup;\nconst mid = 0;\nconst b = dup;\n"},
    };
    const amb_res = try helpers.edit_structured(
        arena,
        amb_fake.unified_files(),
        try args(arena, "{\"path\":\"src/dup.zig\",\"old\":\"dup\",\"new\":\"uniq\"}"),
    );
    try testing.expect(!amb_res.ok);
    try testing.expect(std.mem.find(u8, amb_res.text, "Error:") != null);
    try testing.expect(std.mem.find(u8, amb_res.text, "lines 1, 3") != null);
    try testing.expect(std.mem.find(u8, amb_res.text, "Next step:") != null);
    try testing.expectEqual(@as(usize, 0), amb_fake.written.items.len);

    const near_res = try helpers.edit_structured(
        arena,
        amb_fake.unified_files(),
        try args(arena, "{\"path\":\"src/dup.zig\",\"old\":\"dup\",\"new\":\"uniq\",\"near\":3}"),
    );
    try testing.expect(near_res.ok);
    try testing.expectEqualStrings(
        "const a = dup;\nconst mid = 0;\nconst b = uniq;\n",
        amb_fake.contents.items[0],
    );

    // 2. Atomic rollback: first edit matches, second edit misses -> zero writes
    var roll_fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/r.zig"},
        .texts = &.{"one\ntwo\n"},
    };
    const roll_res = try helpers.edit_structured(
        arena,
        roll_fake.unified_files(),
        try args(
            arena,
            "{\"path\":\"src/r.zig\",\"edits\":[" ++
                "{\"old\":\"one\",\"new\":\"ONE\"}," ++
                "{\"old\":\"missing\",\"new\":\"TWO\"}]}",
        ),
    );
    try testing.expect(!roll_res.ok);
    try testing.expect(std.mem.find(u8, roll_res.text, "Error: edit 2:") != null);
    try testing.expect(std.mem.find(u8, roll_res.text, "No file was written.") != null);
    try testing.expect(std.mem.find(u8, roll_res.text, "Next step:") != null);
    try testing.expectEqual(@as(usize, 0), roll_fake.written.items.len);

    // 3. Missing match single edit
    var miss_fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/m.zig"},
        .texts = &.{"already_new\n"},
    };
    const miss_res = try helpers.edit_structured(
        arena,
        miss_fake.unified_files(),
        try args(arena, "{\"path\":\"src/m.zig\",\"old\":\"absent\",\"new\":\"already_new\"}"),
    );
    try testing.expect(!miss_res.ok);
    try testing.expect(std.mem.find(u8, miss_res.text, "not found") != null);
    try testing.expect(std.mem.find(u8, miss_res.text, "already appears") != null);
    try testing.expect(std.mem.find(u8, miss_res.text, "Next step:") != null);
    try testing.expectEqual(@as(usize, 0), miss_fake.written.items.len);

    // 4. Unknown kinds enum, unknown mode enum, missing target, outside path, bad qid, expect
    var guard_fake: Fake = .{
        .arena = arena,
        .paths = &.{ "src/a.zig", "src/b.zig" },
        .texts = &.{ "old\nold\n", "old\n" },
        .qids = &.{.{ .id = "q1", .paths = &.{"src/a.zig"} }},
    };
    const cases = [_]struct { json: []const u8, needle: []const u8 }{
        .{
            .json = "{\"paths\":[\"src/a.zig\"],\"find\":\"old\",\"with\":\"new\"," ++
                "\"kinds\":[\"prose\"]}",
            .needle = "unknown kind \"prose\"",
        },
        .{
            .json = "{\"mode\":\"bogus\",\"path\":\"src/a.zig\",\"old\":\"old\",\"new\":\"n\"}",
            .needle = "unknown mode \"bogus\"",
        },
        .{
            .json = "{\"find\":\"old\",\"with\":\"new\"}",
            .needle = "missing target",
        },
        .{
            .json = "{\"old\":\"old\",\"new\":\"new\"}",
            .needle = "requires a non-empty path",
        },
        .{
            .json = "{\"steps\":[{\"find\":\"old\",\"with\":\"new\"}]}",
            .needle = "missing target",
        },
        .{
            .json = "{\"paths\":[\"src/a.zig\",\"src/b.zig\"],\"find\":\"old\"," ++
                "\"with\":\"new\",\"expect\":2}",
            .needle = "expected 2 replacements, found 3",
        },
        .{
            .json = "{\"paths\":[\"src/a.zig\",\"src/b.zig\"],\"expect\":2," ++
                "\"steps\":[{\"find\":\"old\",\"with\":\"new\"}]}",
            .needle = "expected 2 changes, found 3",
        },
        .{
            .json = "{\"paths\":\"q_expired\",\"find\":\"old\",\"with\":\"new\"}",
            .needle = "unknown or expired qid",
        },
        .{
            .json = "{\"path\":\"../escape.zig\",\"old\":\"a\",\"new\":\"b\"}",
            .needle = "outside the project",
        },
        .{
            .json = "{\"paths\":[\"/etc/passwd\"],\"find\":\"a\",\"with\":\"b\"}",
            .needle = "outside the project",
        },
        .{
            .json = "{\"path\":\"src/a.zig\",\"old\":\"a\",\"oldText\":\"a\",\"new\":\"b\"}",
            .needle = "duplicate old text field",
        },
        .{
            .json = "{\"path\":\"src/a.zig\",\"old\":\"a\",\"old_text\":\"a\",\"new\":\"b\"}",
            .needle = "duplicate old text field",
        },
        .{
            .json = "{\"path\":\"src/a.zig\",\"old\":\"a\",\"new\":\"b\"," ++
                "\"find\":\"a\",\"with\":\"b\"}",
            .needle = "cannot mix",
        },
    };
    for (cases) |c| {
        const out = try helpers.edit(arena, guard_fake.unified_files(), try args(arena, c.json));
        try testing.expect(out.failed);
        try testing.expect(std.mem.find(u8, out.text, "Error:") != null);
        try testing.expect(std.mem.find(u8, out.text, c.needle) != null);
        try testing.expect(std.mem.find(u8, out.text, "Next step:") != null);
    }
    try testing.expectEqual(@as(usize, 0), guard_fake.written.items.len);
}
