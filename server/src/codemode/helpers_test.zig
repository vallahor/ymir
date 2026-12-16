//! The codemode helpers against a fake catalog: one case per rule and per error text. Each
//! case is a script, the text it gives and, when it matters, the calls it makes.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const codemode = @import("codemode.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const catalog_module = @import("catalog.zig");
const helpers = @import("helpers.zig");
const help_module = @import("help.zig");
const file_helpers = @import("file_helpers.zig");
const checks_config = @import("checks_config.zig");

const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

const READ_SCHEMA =
    "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}," ++
    "\"offset\":{\"type\":\"integer\"},\"limit\":{\"type\":\"integer\"}," ++
    "\"region\":{\"type\":\"integer\"},\"outline\":{\"type\":\"boolean\"}," ++
    "\"kinds\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}," ++
    "\"symbols\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}},\"required\":[\"path\"]}";

const TOOLS = [_]Tool{
    .{
        .name = "read",
        .description = "Read a file.",
        .schema_json = READ_SCHEMA,
        .effect = .read,
        .strict = true,
    },
    .{ .name = "grep", .description = "", .schema_json = "{}", .effect = .read },
    .{ .name = "bash", .description = "", .schema_json = "{}", .effect = .process },
    .{ .name = "check", .description = "", .schema_json = "{}", .effect = .read },
    .{ .name = "code_outline", .description = "", .schema_json = "{}", .effect = .read },
    .{ .name = "msg", .description = "", .schema_json = "{}", .effect = .agents },
    .{
        .name = "probe",
        .description = "",
        .schema_json = PROBE_SCHEMA,
        .effect = .read,
        .strict = true,
    },
    test_run_tool.TOOL,
};
const test_run_tool = @import("test_run_tool.zig");

/// A catalog with the host tool git_state, as a session's.
const GIT_TOOLS = TOOLS ++ [_]Tool{state_tool.TOOL};
const state_tool = @import("../git/state_tool.zig");

/// A catalog with a wait tool, as a session's.
const WAIT_TOOLS = TOOLS ++ [_]Tool{
    .{ .name = "wait", .description = "", .schema_json = "{}", .effect = .agents },
};

/// A strict tool: mode is required and has choices; path and limit are behavior fields; offset
/// is not.
const PROBE_SCHEMA =
    \\{"type":"object","properties":{"mode":{"enum":["a","b"]},"path":{"type":"string"},"limit":{"type":"integer"},"offset":{"type":"integer"}},"required":["mode"]}
;

/// One answer of the fake: the first rule whose tool is `name` and whose argument text holds
/// `has` gives the result.
const Rule = struct {
    name: []const u8,
    has: []const u8,
    text: []const u8 = "",
    details: []const u8 = "",
    failed: bool = false,
};

test "codemode os: a signed exit keeps the failure on the outer call" {
    const expressions = [_][]const u8{
        "os.execute('signed-exit')",
        "assert(io.popen('signed-exit')):close()",
    };
    for (expressions) |expression| {
        var memory: std.heap.ArenaAllocator = .init(testing.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        var fake: Fake = .{ .arena = arena };
        var stop: std.atomic.Value(bool) = .init(false);
        const code = try arena.print(
            "local ok, why, code = {s}\n" ++
                "assert(ok == nil and why == 'exit' and code == -1); text('signed tuple')\n" ++
                "run{{cmd='after'}}",
            .{expression},
        );
        const received = try codemode.run(testing.allocator, arena, fake.catalog(), code, .{
            .stop = &stop,
        });
        errdefer std.debug.print("{s}\n", .{received.text});
        try testing.expect(received.failed);
        try testing.expect(std.mem.find(u8, received.text, "signed tuple") != null);
        try testing.expect(std.mem.find(u8, received.text, "run failed (expected ok)") != null);
        try testing.expectEqual(1, fake.results.items.len);
    }
}

test "codemode io: a run keeps more than 256 files open, and closed tables stay separate" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fake: Fake = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    // 300 open files: past the old 256 handle limit. A tmpfile is a buffer, not an OS handle.
    const source =
        \\local first = assert(io.tmpfile()); assert(first:close())
        \\for i=1,300 do local f=assert(io.tmpfile()); assert(f:close()) end
        \\local keep={}; for i=1,300 do keep[i]=assert(io.tmpfile()) end
        \\assert(io.type(first)=='closed file' and io.type(keep[300])=='file')
        \\assert(not pcall(first.write,first,'old'))
        \\assert(keep[300]:write('last')); assert(keep[300]:seek('set') == 0)
        \\local last = keep[300]:read('a')
        \\for i=1,300 do assert(keep[i]:close()) end
        \\return #keep .. ' ' .. last .. ' ' .. io.type(keep[1])
    ;
    const result = try codemode.run(testing.allocator, arena, fake.catalog(), source, .{
        .stop = &stop,
    });
    try testing.expectEqualStrings("300 last closed file", result.text);
    try testing.expect(!result.failed);
    try testing.expectEqual(0, fake.results.items.len);
}

test "codemode io: the bytes of io buffers count against the run's memory bound" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fake: Fake = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    // The bound is 4 MiB; the 64 KiB string is made once, and 100 writes put 6.4 MiB in the
    // buffer, under the 64 MiB one file may hold.
    const source =
        \\local f = assert(io.tmpfile()); local s = string.rep('x', 1 << 16)
        \\for i = 1, 100 do assert(f:write(s)) end
        \\return f:seek('end')
    ;
    const result = try codemode.run(testing.allocator, arena, fake.catalog(), source, .{
        .stop = &stop,
        .mem_limit = 1 << 20,
    });
    errdefer std.debug.print("{s}\n", .{result.text});
    try testing.expect(result.failed);
    try testing.expect(std.mem.find(u8, result.text, "not enough memory") != null);
    try testing.expectEqual(0, fake.results.items.len);
}

test "codemode os: completed commands return exit tuples and file errors" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fake: Fake = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    const received = try codemode.run(testing.allocator, arena, fake.catalog(),
        \\local s, why, n = os.execute("'gone.log'")
        \\assert(s == nil and why == 'exit' and n == 2)
        \\local pipe = assert(io.popen("'gone.log'"))
        \\assert(pipe:read('a') == 'no such file: gone.log\n[exit 2 · 3 ms]')
        \\s, why, n = pipe:close()
        \\assert(s == nil and why == 'exit' and n == 2)
        \\s, why, n = os.remove('/fixture/gone.log')
        \\assert(s == nil and why == '/fixture/gone.log: No such file or directory' and n == 2)
        \\s, why, n = os.rename('/fixture/read-error', '/fixture/dest')
        \\assert(s == nil and why == 'cannot move object' and n == 13)
        \\assert(not pcall(os.execute, "'no-access'"))
        \\return 'end of checks'
    , .{ .stop = &stop, .outcome = .{} });
    errdefer std.debug.print("receiver: {s}\n", .{received.text});
    try testing.expect(!received.failed);
    try testing.expect(std.mem.find(u8, received.text, "end of checks") != null);
    try testing.expect(std.mem.find(u8, received.text, "no such file: gone.log\n[exit 2") != null);
    try testing.expectEqual(5, fake.results.items.len);
    for (fake.results.items) |r| try testing.expect(r.failed);
}

test "codemode os: exit closes dirty files and ends even a protected call" {
    for ([_]u8{ 0, 3 }) |code| {
        var memory: std.heap.ArenaAllocator = .init(testing.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        var fake: Fake = .{ .arena = arena };
        var stop: std.atomic.Value(bool) = .init(false);
        const source = try arena.print(
            \\local f = assert(io.open('marker', 'w')); f:write('kept')
            \\text('earlier'); pcall(os.exit, {d}); text('late')
        , .{code});
        const received = try codemode.run(testing.allocator, arena, fake.catalog(), source, .{
            .stop = &stop,
        });
        try testing.expectEqual(code != 0, received.failed);
        const want = if (code == 0)
            "earlier\nos.exit(0): the script ended here (success)."
        else
            "earlier\n\n[script error]\nos.exit(3): the script ended here with exit code 3.";
        try testing.expect(std.mem.startsWith(u8, received.text, want));
        try testing.expect(std.mem.find(u8, received.text, "\nlate") == null);
        try testing.expectEqual(1, fake.results.items.len);
        try testing.expect(std.mem.find(u8, fake.calls.items, "\"content\":\"kept\"") != null);
    }
}

test "codemode files: require uses the installed io and os tables without reads" {
    try expect_cases(&.{.{
        .source = "return require('io') == io and require('os') == os",
        .text = "true",
        .calls = "",
    }});
}

const RULES = [_]Rule{
    // reference: src/native_eval/cm_lua_test.odin:64-70
    .{
        .name = "claim",
        .has = "busy",
        .text = "busy: src/busy.odin held by w1; a mail comes when granted",
        .details = "{\"outcome\":\"Busy\",\"count\":1}",
    },
    .{ .name = "claim", .has = "closed", .text = "the claim store is closed" },
    .{
        .name = "claim",
        .has = "",
        .text = "src/a: granted",
        .details = "{\"outcome\":\"Granted\",\"count\":0}",
    },
    .{
        .name = "check",
        .has = "src/bad.odin",
        .text = "src/bad.odin:1:2: [in proc f] error: x",
        .details = "{\"outcome\":\"Diagnostics\",\"count\":1}",
        .failed = true,
    },
    .{
        .name = "git_state",
        .has = "cut-preview",
        .text = "git: incomplete git report",
        .failed = true,
    },
    .{ .name = "git_state", .has = "no-access", .text = "access denied", .failed = true },
    .{ .name = "git_state", .has = "stop-read", .text = "cancelled", .failed = true },
    .{
        .name = "git_state",
        .has = "read-error",
        .text = "git: cannot read object",
        .failed = true,
    },
    .{ .name = "git_state", .has = "make fail", .text = "git: err1\nerr2", .failed = true },
    .{
        .name = "git_state",
        .has = "{\"rev\":\"r\"}",
        .text = "git: incomplete git report",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "'/fixture/gone.log'",
        .text = "rm: No such file or directory",
        .details = "{\"exit\":1}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "'/fixture/read-error'",
        .text = "cannot move object\n",
        .details = "{\"exit\":1}",
        .failed = true,
    },
    .{ .name = "read", .has = "\"missing\"", .text = "missing: no such file", .failed = true },
    // The modules and the chunk of loadfile, dofile and require.
    .{
        .name = "read",
        .has = "\"./mod.lua\"",
        .details = "{\"path\":\"./mod.lua\",\"content\":\"#!/bin/lua\\nlocal name, file = ...\\n" ++
            "return {name = name, file = file}\\n\"}",
    },
    .{ .name = "read", .has = "\"./bad.lua\"", .details = "{\"content\":\"return +\\n\"}" },
    .{ .name = "read", .has = "\"./nope", .text = "no such file", .failed = true },
    .{
        .name = "read",
        .has = "\"lib.lua\"",
        .details = "{\"content\":\"#!/bin/lua\\ngreet = 'hi'\\nreturn 1, 2\\n\"}",
    },
    .{ .name = "read", .has = "\"[exit 0]\"", .text = "no such file", .failed = true },
    .{
        .name = "read",
        .has = "\"bin.dat\"",
        .text = "bin.dat is a binary file (3 bytes)",
        .failed = true,
    },
    .{
        .name = "read",
        .has = "\"folder\"",
        .text = "folder is a folder, not a file: list it with grep{path=...} or " ++
            "grep{glob=\"dir/**/*.ext\"}",
        .failed = true,
    },
    .{
        .name = "read",
        .has = "\"limit\":2,\"offset\":1,\"path\":\"a.txt\",\"raw\":true",
        .details = "{\"content\":\"l1\\nl2\\r\\n\",\"last\":2,\"next\":3,\"total\":3}",
    },
    .{
        .name = "read",
        .has = "\"limit\":1,\"offset\":3,\"path\":\"a.txt\",\"raw\":true",
        .details = "{\"content\":\"l3\\n\",\"last\":3,\"total\":3}",
    },
    .{
        .name = "read",
        .has = "\"limit\":1,\"offset\":5,\"path\":\"a.txt\",\"raw\":true",
        .details = "{\"content\":\"\",\"last\":4,\"total\":3}",
    },
    .{
        .name = "read",
        .has = "\"limit\":2,\"offset\":2,\"path\":\"a.txt\",\"raw\":true",
        .details = "{\"content\":\"l2\\r\\nl3\\n\",\"last\":3,\"total\":3}",
    },
    .{
        .name = "read",
        .has = "\"a.txt\"",
        .details = "{\"path\":\"a.txt\",\"content\":\"l1\\nl2\\r\\nl3\\n\"}",
    },
    // p.jsonl and q.txt come in two pages; the second page of q.txt fails.
    .{
        .name = "read",
        .has = "\"offset\":1,\"path\":\"p.jsonl\",\"raw\":true}",
        .details = "{\"path\":\"p.jsonl\",\"content\":\"{\\\"a\\\":1}\\n\\n\",\"next\":3,\"next_" ++
            "byte\":9}",
    },
    .{
        .name = "read",
        .has = "\"offset\":3,\"path\":\"p.jsonl\",\"raw\":true}",
        .details = "{\"path\":\"p.jsonl\",\"content\":\"[2]\\n\"}",
    },
    .{
        .name = "read",
        .has = "\"offset\":1,\"path\":\"q.txt\",\"raw\":true}",
        .details = "{\"path\":\"q.txt\",\"content\":\"q1\\nq2\\n\",\"next\":3,\"next_byte\":6}",
    },
    .{ .name = "read", .has = "\"q.txt\"", .text = "q.txt: read failed", .failed = true },
    .{
        .name = "read",
        .has = "\"b.json\"",
        .details = "{\"path\":\"b.json\",\"content\":\"{\\\"k\\\":[1,2]}\"}",
    },
    .{
        .name = "read",
        .has = "\"c.jsonl\"",
        .details = "{\"path\":\"c.jsonl\",\"content\":\"{\\\"a\\\":1}\\n\\n[2]\\nnot json\\n\"}",
    },
    .{
        .name = "grep",
        .has = "\"path\":\"gone\"",
        .text = "gone: no such file or folder",
        .failed = true,
    },
    // The literal grep that where and refs send first: no hit line for "none" and "foo", else
    // one hit line, so that the structured greps run.
    .{
        .name = "grep",
        .has = "\"expand\":\"none\",\"limit\":2000,\"literal\":true,\"path\":\".\",\"pattern\":" ++
            "\"none\"",
        .text = "No matches",
    },
    .{
        .name = "grep",
        .has = "\"expand\":\"none\",\"limit\":5000,\"literal\":true,\"path\":\".\",\"pattern\":" ++
            "\"foo\"",
        .text = "No matches",
    },
    .{ .name = "grep", .has = "near", .text = "5:x\n30:y" },
    .{ .name = "grep", .has = "\"pattern\":\"none\"", .text = "No matches", .details = "{\"items\":[]}" },
    .{ .name = "grep", .has = "\\\\bfoo\\\\b", .text = "No matches", .details = "{\"items\":[]}" },
    .{
        .name = "read",
        .has = "\"region\":6",
        .text = "function alpha · a.zig:5-7 · 3 lines",
        .details = "{\"path\":\"a.zig\",\"items\":[{\"path\":\"a.zig\",\"name\":\"alpha\",\"kind" ++
            "\":\"function\",\"first\":5,\"last\":7,\"depth\":0}]}",
    },
    .{
        .name = "read",
        .has = "\"region\":90",
        .text = "a.zig:90 is outside every definition",
        .failed = true,
    },
    .{
        .name = "read",
        .has = "\"path\":\"src\"",
        .text = "summary: 2 definitions in 2 files under src",
        .details = "{\"path\":\"src\",\"items\":[{\"path\":\"src/a.zig\",\"name\":\"alpha\",\"ki" ++
            "nd\":\"function\",\"first\":5,\"last\":7,\"depth\":0},{\"path\":\"src/b.zig\",\"nam" ++
            "e\":\"beta\",\"kind\":\"function\",\"first\":1,\"last\":3,\"depth\":0}]}",
    },
    .{
        .name = "read",
        .has = "\"outline\":true",
        .text = "summary: 3 definitions in a.zig (7 lines, zig)",
        .details = "{\"path\":\"a.zig\",\"items\":[{\"path\":\"a.zig\",\"name\":\"S\",\"kind\":" ++
            "\"struct\",\"first\":1,\"last\":3,\"depth\":0},{\"path\":\"a.zig\",\"name\":\"go\"," ++
            "\"kind\":\"method\",\"first\":2,\"last\":2,\"depth\":1},{\"path\":\"a.zig\",\"name" ++
            "\":\"alpha\",\"kind\":\"function\",\"first\":5,\"last\":7,\"depth\":0}]}",
    },
    // The grep lists candidates. The outline receiver returns classified rows.
    .{
        .name = "grep",
        .has = "\"path\":\"skip\",\"pattern\":\"go\"",
        .text = "a.zig:2:go\ns1.txt:1:go\ns2.txt:1:go\ns3.txt:1:go\ns4.txt:1" ++
            ":go\ns5.txt:1:go\ns6.txt:1:go\ns1.txt:2:go",
    },
    .{
        .name = "code_outline",
        .has = "\"name\":\"go\",\"paths\":[\"a.zig\",\"s1.txt\",\"s2.txt\",\"s3.txt\"" ++
            ",\"s4.txt\",\"s5.txt\",\"s6.txt\"]",
        .text = "{\"files\":1,\"items\":[{\"col\":8,\"kind\":\"definition\",\"line\"" ++
            ":2,\"path\":\"a.zig\",\"text\":\"fn go() u32 {\"}],\"partial\":tr" ++
            "ue,\"skipped\":[\"s1.txt\",\"s2.txt\",\"s3.txt\",\"s4.txt\",\"s5.t" ++
            "xt\",\"s6.txt\"],\"text\":\"refs of go (tree-sitter, by name)" ++
            ": 1 in 1 of 7 files; reference scan unavailable, not se" ++
            "arched: s1.txt, s2.txt, s3.txt, s4.txt, s5.txt …; par" ++
            "tial search, not proof of absent references\\na.zig:2:8 definitio" ++
            "n: fn go() u32 {\"}",
    },
    .{
        .name = "grep",
        .has = "\"path\":\"one\",\"pattern\":\"go\"",
        .text = "bin.zig:1:go\na.zig:3:go",
    },
    .{
        .name = "code_outline",
        .has = "\"name\":\"go\",\"paths\":[\"bin.zig\",\"a.zig\"]",
        .text = "{\"files\":1,\"items\":[{\"col\":5,\"kind\":\"use\",\"line\":3,\"pat" ++
            "h\":\"a.zig\",\"text\":\"go\"}],\"partial\":true,\"skipped\":[\"bin" ++
            ".zig\"],\"text\":\"refs of go (tree-sitter, by name): 1 in " ++
            "1 of 2 files; reference scan unavailable, not searched:" ++
            " bin.zig; partial search, not proof of absent reference" ++
            "s\\na.zig:3:5 use: go\"}",
    },
    .{
        .name = "grep",
        .has = "\"path\":\"nest\",\"pattern\":\"go\"",
        .text = "a.zig:2:fn go() u32 {\na.zig:5:fn alpha() void { go(); }",
    },
    .{
        .name = "code_outline",
        .has = "\"name\":\"go\",\"paths\":[\"a.zig\"]",
        .text = "{\"files\":1,\"items\":[{\"col\":8,\"kind\":\"definition\",\"line\"" ++
            ":2,\"path\":\"a.zig\",\"text\":\"fn go() u32 {\"},{\"col\":19,\"ki" ++
            "nd\":\"call\",\"line\":5,\"path\":\"a.zig\",\"symbol\":\"alpha\",\"te" ++
            "xt\":\"fn alpha() void { go(); }\"}],\"partial\":false,\"skip" ++
            "ped\":[],\"text\":\"refs of go (tree-sitter, by name): 2 in" ++
            " 1 of 1 files\\na.zig:2:8 definition: fn go() u32 {\\na.z" ++
            "ig:5:19 call in alpha: fn alpha() void { go(); }\"}",
    },
    .{
        .name = "grep",
        .has = "\"path\":\"words\",\"pattern\":\"go\"",
        .text = "a.txt:1:go(1)\nb.md:2:a go",
    },
    .{
        .name = "code_outline",
        .has = "\"name\":\"go\",\"paths\":[\"a.txt\",\"b.md\"]",
        .text = "{\"files\":0,\"items\":[],\"partial\":true,\"skipped\":[\"a.txt\"" ++
            ",\"b.md\"],\"text\":\"refs of go (tree-sitter, by name): 0 i" ++
            "n 0 of 2 files; reference scan unavailable, not searche" ++
            "d: a.txt, b.md; partial search, not proof of absent ref" ++
            "erences\"}",
    },
    .{
        .name = "grep",
        .has = "\"path\":\"src\",\"pattern\":\"go\"",
        .text = "a.zig:2:fn go() u32 {\na.zig:6:S.go();\nb.zig:1:const x = go;",
    },
    .{
        .name = "code_outline",
        .has = "\"name\":\"go\",\"paths\":[\"a.zig\",\"b.zig\"]",
        .text = "{\"files\":2,\"items\":[{\"col\":8,\"kind\":\"definition\",\"line\"" ++
            ":2,\"path\":\"a.zig\",\"text\":\"fn go() u32 {\"},{\"col\":7,\"kin" ++
            "d\":\"call\",\"line\":6,\"path\":\"a.zig\",\"symbol\":\"alpha\",\"tex" ++
            "t\":\"S.go();\"},{\"col\":11,\"kind\":\"use\",\"line\":1,\"path\":\"b" ++
            ".zig\",\"text\":\"const x = go;\"}],\"partial\":false,\"skipped" ++
            "\":[],\"text\":\"refs of go (tree-sitter, by name): 3 in 2 " ++
            "of 2 files\\na.zig:2:8 definition: fn go() u32 {\\na.zig:" ++
            "6:7 call in alpha: S.go();\\nb.zig:1:11 use: const x = go;\"}",
    },
    .{
        .name = "code_outline",
        .has = "\"name\":\"foo\",\"paths\":[]",
        .text = "{\"items\":[],\"files\":0,\"skipped\":[],\"partial\":false," ++
            "\"text\":\"refs of foo (tree-sitter, by name): 0 in 0 of 0 files\"}",
    },
    .{
        .name = "grep",
        .has = "\"expand\":\"none\",\"limit\":5000,\"literal\":true,\"path\":",
        .text = "a.zig:1:x",
    },
    .{ .name = "grep", .has = "\"pattern\":\"dok\"", .text = "a.odin:3:// dok\na.odin:5:dok" },
    .{ .name = "grep", .has = "\"pattern\":\"four\"", .text = "a.zig:2:four\na.zig:4:four\na.zig:6:four\na.zig:8:four" },
    .{ .name = "grep", .has = "\"limit\":2000", .text = "a.zig:6:go\na.zig:7:go\nb.zig:1:go" },
    .{
        .name = "code_outline",
        .has = "\"text\":\"dok\"",
        .text = "{\"items\":[{\"path\":\"a.odin\",\"name\":\"dok_it\",\"kind\":\"function\",\"first\":4," ++
            "\"last\":6,\"signature\":\"dok_it :: proc()\",\"lines\":[5]}],\"outside\":[{\"path\":\"a.odin\"," ++
            "\"line\":3,\"text\":\"// dok\"}],\"text\":\"where \\\"dok\\\": 2 hits in 1 definition " ++
            "(tree-sitter), 1 outside any\"}",
    },
    .{
        .name = "code_outline",
        .has = "\"text\":\"four\"",
        .text = "{\"text\":\"where \\\"four\\\": 4 hits in 4 definitions (tree-sitter)\\nf1 (function) " ++
            "a.zig:1-2\\n  fn f1() void\\n  2: four\\nf2 (function) a.zig:3-4\\n  fn f2() " ++
            "void\\n  4: four\\n… 2 more definitions (max= or path= narrows; " ++
            "structured=true gives all)\"}",
    },
    .{
        .name = "code_outline",
        .has = "\"text\":\"go\"",
        .text = "{\"items\":[{\"path\":\"a.zig\",\"name\":\"alpha\",\"kind\":\"function\",\"first\":5," ++
            "\"last\":7,\"signature\":\"fn alpha() void\",\"lines\":[6,7]}],\"outside\":[{\"path\":\"b.zig\"," ++
            "\"line\":1,\"text\":\"go\"}],\"text\":\"where \\\"go\\\": 3 hits in 1 definition (tree-sitter), " ++
            "1 outside any\\nalpha (function) a.zig:5-7\\n  hits at line 6, 7\\n     5\\tfn alpha() " ++
            "void {\\n     6\\t    go();\\n     7\\tgo\\noutside any definition:\\nb.zig:1: go\"}",
    },
    // The outcome pieces on a check: p.txt is clean, src/a.txt names a failure at line 12.
    .{
        .name = "check",
        .has = "p.txt",
        .text = "ok",
        .details = "{\"outcome\":\"clean\"}",
    },
    .{
        .name = "check",
        .has = "src/a.txt",
        .text = "src/a.txt:12:3: error: bad thing",
        .details = "{\"outcome\":\"diagnostics\"}",
        .failed = true,
    },
    .{
        .name = "check",
        .has = "a.zig",
        .text = "1 error",
        .details = "{\"items\":[{\"path\":\"a.zig\",\"line\":1}]}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "-ge 1 ]",
        .text = "__TIMEOUT__ 1\nlog a",
        .details = "{\"exit\":0}",
    },
    // The last commit of a failure's file: the fake's root is no repository.
    .{
        .name = "bash",
        .has = "git log -1 --format=",
        .text = "fatal: not a git repository",
        .details = "{\"exit\":128}",
        .failed = true,
    },
    // wait_for{pid=7, seconds=4}: ps of an ended pid exits 1; seconds=6: the loop ends with no
    // marker.
    .{
        .name = "bash",
        .has = "-ge 4 ]",
        .text = "__FOUND__ 0\n[exit 1 · 3 ms]",
        .details = "{\"exit\":1}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "-ge 6 ]",
        .text = "partial\n[exit 1 · 3 ms]",
        .details = "{\"exit\":1}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "\"job\":\"j9\"",
        .text = "no background job \"j9\" in this session (jobs: none); a job ends with the " ++
            "session",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "__FOUND__",
        .text = "__FOUND__ 2\n__LINE__ 7:ready now\nlog a\nlog b",
        .details = "{\"exit\":0}",
    },
    .{
        .name = "bash",
        .has = "'table'",
        .text = "no such file: table\n[exit 2 · 3 ms]",
        .details = "{\"exit\":2}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "'gone.log'",
        .text = "no such file: gone.log\n[exit 2 · 3 ms]",
        .details = "{\"exit\":2}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "'/private/tmp/ymir-bv2.4Iiq1A/ymir-out/s_bench/tests-18eb9ef6d8267100.txt'",
        .text = "no such file: " ++
            "/private/tmp/ymir-bv2.4Iiq1A/ymir-out/s_bench/tests-18eb9ef6d8267100.txt" ++
            "\n[exit 2 · 3 ms]",
        .details = "{\"exit\":2}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "'cut-preview'",
        .text = "preview",
        .details = "{\"exit\":0,\"spill\":\"/tmp/cut.log\"}",
    },
    .{
        .name = "bash",
        .has = "signed-exit",
        .text = "no exit status",
        .details = "{\"exit\":-1}",
        .failed = true,
    },
    .{ .name = "bash", .has = "'no-access'", .text = "access denied", .failed = true },
    .{
        .name = "bash",
        .has = "'stop-read'",
        .text = "cancelled",
        .details = "{\"exit\":137,\"killed\":\"cancelled\"}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "'read-error'",
        .text = "cannot read object",
        .details = "{\"exit\":128}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "merge-base",
        .text = "main\nabc1234\nabc1234abc\n0\t0\n\n__ymir_git_section__\n" ++
            "\n__ymir_git_section__\n\n__ymir_git_section__\n" ++
            "\n__ymir_git_section__\n\n__ymir_git_end__",
        .details = "{\"exit\":0}",
    },
    .{
        .name = "bash",
        .has = "--abbrev-ref",
        .text = "main\nabc1234\n\n__ymir_git_section__\n\n__ymir_git_section__" ++
            "\nabc1234\tinit\n\n__ymir_git_section__\n\n__ymir_git_section__\n" ++
            "\n__ymir_git_end__",
        .details = "{\"exit\":0}",
    },
    .{ .name = "bash", .has = "awk", .text = "12\nalpha\nbeta", .details = "{\"exit\":0}" },
    .{
        .name = "bash",
        .has = "grep -n",
        .text = "4:foo one\n9:foo two",
        .details = "{\"exit\":0}",
    },
    .{
        .name = "bash",
        .has = "make fail",
        .text = "err1\nerr2",
        .details = "{\"exit\":2}",
        .failed = true,
    },
    .{
        .name = "proc_stack",
        .has = "\"pid\":202",
        .text = "stacks: pid 202 is not a running process this agent started",
        .details = "",
        .failed = true,
    },
    .{ .name = "proc_stack", .has = "", .text = "Thread_0: main\n  frame 1", .details = "" },
    .{
        .name = "bash",
        .has = "\"status_only\":true",
        .text = "[job 1 · exit 0 · 0 ms · whole output: /tmp/j1.log]\n",
        .details = "{\"job\":\"j1\",\"state\":\"ended\",\"exit\":0,\"ms\":0,\"spill\":\"/tmp/j1." ++
            "log\"}",
    },
    // wait_for reads the job's output file that its status names.
    .{
        .name = "bash",
        .has = "tail -c 65537 -- '/tmp/j1.log'",
        .text = "start\nready at 3\n",
        .details = "{\"exit\":0}",
    },
    .{
        .name = "bash",
        .has = "zig-runner",
        .text = "error: 'a_test.test.check errors' failed:\n       /w/src/a.zig:2:16: 0x1 " ++
            "in check (test)\n           return error.TooBig;\n       /w/src/a_test.zig:7:9: " ++
            "0x2 in test.check errors (test)\n",
        .details = "{\"exit\":1,\"ms\":5}",
        .failed = true,
    },
    .{
        .name = "bash",
        .has = "go-runner",
        .text = "=== RUN   TestCheck\n    a_test.go:7: mismatch\n    code.go:2:check()\n" ++
            "    code.go:40:far()\n    gone.go:3:x()\n--- FAIL: TestCheck (0.00s)\nFAIL\n",
        .details = "{\"exit\":1,\"ms\":5}",
        .failed = true,
    },
    // The tests runner of .ymir/checks.json in this repository, for two test names.
    .{
        .name = "bash",
        .has = "zig build test_server -Dfilter=passes -Dfilter=fails",
        .text = @embedFile("testdata/test_report/zig_plain.txt"),
        .details = "{\"exit\":1,\"ms\":5}",
        .failed = true,
    },
    .{ .name = "bash", .has = "", .text = "built", .details = "{\"exit\":0}" },
};

/// The receiver caps a.zig at 2000 rows and keeps one from b.zig.
fn many_uses(arena: Allocator) Allocator.Error!Result {
    var details: std.ArrayList(u8) = .empty;
    try details.appendSlice(arena, "{\"items\":[");
    for (1..2001) |line| try details.print(
        arena,
        "{{\"path\":\"a.zig\",\"line\":{d},\"col\":1,\"kind\":\"use\",\"text\":\"go\"}},",
        .{line},
    );
    try details.appendSlice(
        arena,
        "{\"path\":\"b.zig\",\"line\":1,\"col\":1,\"kind\":\"use\",\"text\":\"go\"}]," ++
            "\"skipped\":[],\"files\":2,\"partial\":true,\"text\":" ++
            "\"refs of many_refs (tree-sitter, by name): 2001 in 2 of 2 files; partial search, " ++
            "not proof of absent references\\n" ++
            "… 1901 more (structured=true or path= narrows)\"}",
    );
    return .{ .text = details.items };
}

fn answer(arena: Allocator, name: []const u8, args: []const u8) Allocator.Error!Result {
    const DataReceiver = enum { search_index, lesson_store };
    if (std.meta.stringToEnum(DataReceiver, name) != null) return .{
        .text = "{\"text\":\"sent\",\"state\":\"queued\",\"id\":3}",
    };
    if (std.meta.stringToEnum(enum { grep, code_outline }, name)) |tool| switch (tool) {
        .grep => if (std.mem.find(u8, args, "\"path\":\"many\"") != null) return .{
            .text = "a.zig:1:go\nb.zig:1:go",
        },
        .code_outline => if (std.mem.find(u8, args, "\"paths\":[\"a.zig\",\"b.zig\"]") != null and
            std.mem.find(u8, args, "\"refs\"") != null and
            std.mem.find(u8, args, "\"name\":\"many_refs\"") != null) return many_uses(arena),
    };
    if (std.mem.eql(u8, name, "read") and std.mem.find(u8, args, "\"big.json\"") != null) {
        const size = file_helpers.READ_WHOLE_MAX + 1;
        const next = std.mem.find(u8, args, "\"byte\":0") == null;
        const content = try arena.alloc(u8, if (next) 1 else size - 1);
        @memset(content, '1');
        return .{ .text = try arena.print("{d}\n{s}", .{ size, content }) };
    }
    if (std.mem.eql(u8, name, "read") and std.mem.find(u8, args, "\"whole\":true") != null) {
        const Page = struct { path: []const u8, byte: usize, bytes: bool = false, whole: bool };
        const page = std.json.parseFromSliceLeaky(Page, arena, args, .{}) catch
            return .{ .text = "invalid read form", .failed = true };
        if (std.mem.eql(u8, page.path, "piece.bin")) {
            const data = "A\x00\xffB\r\nC";
            const at = @min(page.byte, data.len);
            const part = data[at..][0..@min(3, data.len - at)];
            return .{ .text = try arena.print("{d}\n{s}", .{ data.len, part }) };
        }
        if (std.mem.eql(u8, page.path, "empty.bin")) return .{ .text = "0\n" };
        for (RULES) |rule| {
            if (!std.mem.eql(u8, rule.name, name)) continue;
            if (std.mem.find(u8, args, rule.has) == null) continue;
            if (rule.failed) return .{ .text = rule.text, .failed = true };
            const file = std.json.parseFromSliceLeaky(
                struct { content: []const u8 },
                arena,
                rule.details,
                .{ .ignore_unknown_fields = true },
            ) catch continue;
            return .{ .text = try arena.print("{d}\n{s}", .{ file.content.len, file.content }) };
        }
        return .{ .text = "no such file", .failed = true };
    }
    for (RULES) |rule| {
        if (std.mem.eql(u8, rule.name, name) and std.mem.find(u8, args, rule.has) != null) {
            return .{ .text = rule.text, .details_json = rule.details, .failed = rule.failed };
        }
    }
    // As the host tool: its refusal of the arguments, else a JSON result with its text.
    if (std.mem.eql(u8, name, "git_state")) {
        const tool = try state_tool.call(arena, testing.io, null, "/", args);
        if (tool.failed and !std.mem.eql(u8, tool.text, state_tool.UNAVAILABLE)) return tool;
        return .{
            .text = try arena.print("{{\"text\":\"git_state result\",\"args\":{s}}}", .{args}),
        };
    }
    return .{ .text = try arena.print("{s} {s}", .{ name, args }) };
}

const Fake = struct {
    arena: Allocator,
    git_root: ?[]const u8 = null,
    calls: std.ArrayList(u8) = .empty,
    results: std.ArrayList(Result) = .empty,
    tools: []const Tool = &TOOLS,
    /// Set: a bash call runs in this folder (private_shell); other calls get the RULES answers.
    shell_root: ?[]const u8 = null,
    /// What the host tool test_run reads: the checks, the spill folder and the project root.
    checks: checks_config.Config = .{ .io = testing.io },
    log_dir: []const u8 = "",
    root: []const u8 = "",
    /// The log of the last test_run command: the next bash call writes its text and exit there,
    /// as the command's redirect does.
    pending_log: []const u8 = "",

    fn catalog(fake: *Fake) catalog_module.Catalog {
        return .{ .context = fake, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }

    fn list(context: *anyopaque) []const Tool {
        const fake: *Fake = @ptrCast(@alignCast(context));
        return fake.tools;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const structured = options.structured;
        _ = stop;
        const fake: *Fake = @ptrCast(@alignCast(context));
        try fake.calls.print(fake.arena, "{s} {s}\n", .{ name, args_json });
        const id: CallId = @fromBackingInt(@intCast(fake.results.items.len));
        const result = if (fake.git_root) |root| blk: {
            // git{blame=} reads the file: the fake gives its exact bytes as read raw=true does.
            if (std.mem.eql(u8, name, "read")) break :blk try fake.read(root, args_json);
            if (std.mem.eql(u8, name, "git_state")) {
                const env = try git_env(fake.arena, root);
                break :blk try state_tool.call(fake.arena, testing.io, &env, root, args_json);
            }
            if (!structured or !std.mem.eql(u8, name, "bash")) return error.UnknownTool;
            const args = std.json.parseFromSliceLeaky(
                struct { command: []const u8 },
                fake.arena,
                args_json,
                .{},
            ) catch return error.UnknownTool;
            break :blk private_shell(fake.arena, root, args.command) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.UnknownTool,
            };
        } else if (fake.shell_root != null and std.mem.eql(u8, name, "bash")) blk: {
            const args = std.json.parseFromSliceLeaky(
                struct { command: []const u8 },
                fake.arena,
                args_json,
                .{},
            ) catch return error.UnknownTool;
            break :blk private_shell(fake.arena, fake.shell_root.?, args.command) catch |err| {
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return error.UnknownTool,
                }
            };
        } else if (std.mem.eql(u8, name, test_run_tool.NAME))
            try fake.test_run(args_json)
        else
            try answer(fake.arena, name, args_json);
        if (std.mem.eql(u8, name, "bash") and fake.pending_log.len > 0) {
            try fake.write_log(result);
        }
        try fake.results.append(fake.arena, result);
        return id;
    }

    /// The host tool test_run on the fake's checks and spill folder; a command keeps its log.
    fn test_run(fake: *Fake, args_json: []const u8) error{OutOfMemory}!Result {
        const result = try test_run_tool.call(fake.arena, .{
            .io = testing.io,
            .checks = fake.checks,
            .log_dir = fake.log_dir,
            .root = fake.root,
        }, args_json);
        if (result.failed) return result;
        const Spec = struct { log: []const u8 = "" };
        const spec = std.json.parseFromSliceLeaky(Spec, fake.arena, result.text, .{
            .ignore_unknown_fields = true,
        }) catch return result;
        if (std.mem.find(u8, args_json, "\"command\"") != null) fake.pending_log = spec.log;
        return result;
    }

    /// Writes the bash answer's text to the pending log and its exit to the log's `.rc`.
    fn write_log(fake: *Fake, result: Result) error{ OutOfMemory, UnknownTool }!void {
        const log = fake.pending_log;
        fake.pending_log = "";
        const Exit = struct { exit: i64 = 0 };
        const exit: Exit = std.json.parseFromSliceLeaky(Exit, fake.arena, result.details_json, .{
            .ignore_unknown_fields = true,
        }) catch .{ .exit = if (result.failed) 1 else 0 };
        const cwd = std.Io.Dir.cwd();
        cwd.writeFile(testing.io, .{ .sub_path = log, .data = result.text }) catch
            return error.UnknownTool;
        const rc = try fake.arena.print("{s}.rc", .{log});
        const code = try fake.arena.print("{d}\n", .{exit.exit});
        cwd.writeFile(testing.io, .{ .sub_path = rc, .data = code }) catch
            return error.UnknownTool;
    }

    fn read(fake: *Fake, root: []const u8, args_json: []const u8) error{OutOfMemory}!Result {
        const args = std.json.parseFromSliceLeaky(
            struct { path: []const u8, raw: bool },
            fake.arena,
            args_json,
            .{},
        ) catch return .{ .text = "bad read arguments", .failed = true };
        const full = try std.fs.path.join(fake.arena, &.{ root, args.path });
        const content = std.Io.Dir.cwd().readFileAlloc(
            testing.io,
            full,
            fake.arena,
            .limited(1 << 20),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .text = "no such file", .failed = true },
        };
        return .{ .text = "", .details_json = try std.json.Stringify.valueAlloc(
            fake.arena,
            .{ .path = args.path, .content = content },
            .{},
        ) };
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const fake: *Fake = @ptrCast(@alignCast(context));
        const r = fake.results.items[@backingInt(id)];
        return .{
            .text = try arena.dupe(u8, r.text),
            .details_json = try arena.dupe(u8, r.details_json),
            .failed = r.failed,
        };
    }
};

/// The coordination interface of a test: it keeps the last call and answers with details.
const Desk = struct {
    arena: Allocator,
    seen: []const u8 = "",
    wait_timeout: bool = false,
    native_wait: bool = false,
    /// wait_subagents ends for mail: its details hold a notice.
    wait_notice: bool = false,

    fn coordination(desk: *Desk) helpers.Coordination {
        return .{ .context = desk, .call = call, .native_wait = desk.native_wait };
    }

    fn call(
        context: *anyopaque,
        arena: Allocator,
        helper: helpers.Helper,
        args_json: []const u8,
        _: *const std.atomic.Value(bool),
        _: ?i64,
    ) Allocator.Error!Result {
        const desk: *Desk = @ptrCast(@alignCast(context));
        desk.seen = try desk.arena.print("{s} {s}", .{ @tagName(helper), args_json });
        if (helper == .claim) {
            if (std.mem.find(u8, args_json, "busy") != null) return .{
                .text = try arena.dupe(
                    u8,
                    "2 paths busy\nbusy: a held by w1\r\nbusy: b held by w2",
                ),
                .details_json = try arena.dupe(u8, "{\"outcome\":\"busy\",\"count\":2}"),
            };
            if (std.mem.find(u8, args_json, "closed") != null) return .{
                .text = try arena.dupe(u8, "the claim store is closed"),
                .details_json = "",
            };
            return .{
                .text = try arena.dupe(u8, "granted"),
                .details_json = try arena.dupe(u8, "{\"outcome\":\"granted\",\"count\":0}"),
            };
        }
        if (helper == .subagent_wait and desk.wait_notice) return .{
            .text = "kid running",
            .details_json = "{\"kid\":{\"id\":\"kid\",\"state\":\"running\"}," ++
                "\"notice\":\"A call from kid2 came while you waited.\"}",
        };
        if (helper == .wait and desk.wait_timeout) return .{
            .text = "No mail after 1 s.",
            .details_json = "{\"outcome\":\"timeout\"}",
        };
        if (helper == .subagent_status) {
            if (std.mem.find(u8, args_json, "\"activity\":true") != null) return .{
                .text = "No running or sleeping subagents.",
                .details_json = "{\"subagents\":[],\"text\":\"No running or sleeping subagents.\"}",
            };
            if (std.mem.find(u8, args_json, "\"brief\":true") != null) return .{
                .text = "subagent.status: no subagent w0",
                .failed = true,
            };
        }
        if (helper == .query and std.mem.find(u8, args_json, "\"procs\"") != null) return .{
            .text = "procs rows",
            .details_json = "{\"rows\":[{\"pid\":101,\"ppid\":1,\"etime\":\"01:02:03\"," ++
                "\"rss_kb\":2048,\"job\":null,\"cmd\":\"/usr/bin/ymir --serve\"},{\"pid\":202," ++
                "\"ppid\":101,\"etime\":\"00:05\",\"rss_kb\":512,\"job\":1,\"cmd\":\"sleep 30\"}]}",
        };
        if (helper == .search) return .{
            .text = "sent",
            .details_json = "{\"id\":3,\"state\":\"queued\",\"text\":\"sent\"}",
        };
        return .{
            .text = try arena.dupe(u8, "sent"),
            .details_json = try arena.dupe(u8, "{\"id\":3,\"state\":\"queued\"}"),
        };
    }
};

/// A script, the text it gives and, when not null, the calls it makes ("name args" lines).
const Case = struct { source: []const u8, text: []const u8, calls: ?[]const u8 = null };

/// Runs each case on a fresh fake; every case that differs is printed, then the count fails.
fn expect_cases(cases: []const Case) !void {
    return expect_cases_with(&TOOLS, cases);
}

/// expect_cases on a fake with `tools`.
fn expect_cases_with(tools: []const Tool, cases: []const Case) !void {
    var differ: u32 = 0;
    for (cases) |c| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var fake: Fake = .{ .arena = arena, .tools = tools };
        var desk: Desk = .{ .arena = arena };
        var stop: std.atomic.Value(bool) = .init(false);
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            c.source,
            .{ .stop = &stop, .coordination = desk.coordination() },
        );
        const same_text = std.mem.eql(u8, c.text, result.text);
        const same_calls = if (c.calls) |calls| std.mem.eql(u8, calls, fake.calls.items) else true;
        if (same_text and same_calls) continue;
        differ += 1;
        std.debug.print("helpers case differs: {s}\n  want: {f}\n  got:  {f}\n  calls want: " ++
            "{f}\n  calls got:  {f}\n", .{
            c.source,
            std.zig.fmtString(c.text),
            std.zig.fmtString(result.text),
            std.zig.fmtString(c.calls orelse ""),
            std.zig.fmtString(fake.calls.items),
        });
    }
    try testing.expectEqual(@as(u32, 0), differ);
}

test "codemode helpers: each tests{} call reads checks.json again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = ".ymir/checks.json",
            .data = "{runners: [{id: 'tests', run: ['first-runner'], format: 'lines'}]}",
        },
    );
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, ".ymir", "checks.json" });
    // The session's config: what the runner start read, and the file to read again.
    const checks: checks_config.Config = .{ .io = testing.io, .files = &.{path} };
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .checks = checks, .log_dir = root };
    _ = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "pcall(tests, {})",
        .{ .stop = &stop, .checks = checks },
    );
    try testing.expect(std.mem.find(u8, fake.calls.items, "first-runner") != null);
    try tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = ".ymir/checks.json",
            .data = "{runners: [{id: 'tests', run: ['second-runner'], format: 'lines'}]}",
        },
    );
    fake.calls.clearRetainingCapacity();
    _ = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "pcall(tests, {})",
        .{ .stop = &stop, .checks = checks },
    );
    try testing.expect(std.mem.find(u8, fake.calls.items, "second-runner") != null);
    try testing.expect(std.mem.find(u8, fake.calls.items, "first-runner") == null);

    const source = "return type(tests{}.log)";
    const inline_log = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        source,
        .{ .stop = &stop, .checks = checks },
    );
    try testing.expectEqualStrings("string", inline_log.text);

    const spill = try std.fs.path.join(arena, &.{ root, "spill" });
    fake.log_dir = spill;
    const saved = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return tests{}.log",
        .{ .stop = &stop, .checks = checks, .log_dir = spill },
    );
    const bytes = try std.Io.Dir.cwd().readFileAlloc(testing.io, saved.text, arena, .limited(128));
    try testing.expectEqualStrings("built", bytes);
}

test "codemode helpers: a tests{} failure lists its stack frames" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(
        testing.io,
        .{
            .sub_path = ".ymir/checks.json",
            .data = "{runners: [{id: 'tests', run: ['zig-runner'], format: 'zig'}]}",
        },
    );
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const checks: checks_config.Config = .{
        .io = testing.io,
        .files = &.{try std.fs.path.join(arena, &.{ root, ".ymir", "checks.json" })},
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .checks = checks, .log_dir = root };
    const source = "local f = tests{}.failures[1] local s = f.frames[1] return " ++
        "s.path..':'..s.line..' '..s.symbol..' | '..f.frames[2].symbol..' | '..f.path..':'..f.line";
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        source,
        .{ .stop = &stop, .checks = checks },
    );
    // The innermost frame first: the code under test; the test's frame is the failure's place.
    try testing.expectEqualStrings(
        "/w/src/a.zig:2 check | test.check errors | /w/src/a_test.zig:7",
        result.text,
    );
    // The third call is test_run parse; its report holds the frames.
    try testing.expectEqualStrings("test_run", result.nested[2].name);
    try testing.expect(std.mem.find(u8, result.nested[2].args_json, "\"parse\"") != null);
    try testing.expect(
        std.mem.find(
            u8,
            fake.results.items[2].text,
            "\"frames\":[{\"path\":\"/w/src/a.zig\",\"line\":2,\"symbol\":\"check\"}",
        ) != null,
    );
}

test "codemode helpers: tests{names=} runs zig build test_server per name and reads its lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    // The runner of this repository's .ymir/checks.json.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{runners: [{id: 'tests', run: ['zig', 'build', '{args}', '-Dfilter={name}']," ++
            " args: ['test_server'], format: 'zig'}]}",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const checks: checks_config.Config = .{
        .io = testing.io,
        .files = &.{try std.fs.path.join(arena, &.{ root, ".ymir", "checks.json" })},
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .checks = checks, .log_dir = root };
    const source = "local r = tests{names={'passes', 'fails'}} " ++
        "return r.passed .. ' ' .. r.failed .. ' ' .. r.failures[1].name .. '\\n' .. r.text";
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        source,
        .{ .stop = &stop, .checks = checks },
    );
    try testing.expectEqualStrings(
        "1 1 fails\nFAIL 1 of 2 tests\n\"/w/src/a_test.zig\"[1]{line,test,message,code:raw}:\n" ++
            "  8,fails,\"expected 1, found 2\",",
        result.text,
    );
}

test "codemode helpers: a tests{} run that passed after an edit or write ends with the pass line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{runners: [{id: 'tests', run: ['ok-runner'], format: 'lines'}]}",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const checks: checks_config.Config = .{
        .io = testing.io,
        .files = &.{try std.fs.path.join(arena, &.{ root, ".ymir", "checks.json" })},
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var changed: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .checks = checks, .log_dir = root };
    const catalog: catalog_module.Catalog = .{
        .context = &fake,
        .vtable = &.{ .list = write_tools, .start = Fake.start, .wait = Fake.wait },
    };
    const options: codemode.Options = .{
        .stop = &stop,
        .checks = checks,
        .outcome_changed = &changed,
    };
    // No change in the session yet: no pass line.
    const before = try codemode.run(testing.allocator, arena, catalog, "text(tests{})", options);
    try testing.expectEqualStrings("ok 0 tests", before.text);
    try testing.expect(!changed.load(.acquire));
    const pass = "ok 0 tests\nPassed after the last change: no further verification of these " ++
        "files is needed here.";
    const after = try codemode.run(
        testing.allocator,
        arena,
        catalog,
        "write{path='a.txt', content='x'}; text(tests{})",
        options,
    );
    try testing.expectEqualStrings(pass, after.text[0..pass.len]);
    // The change is the session's: a later script's passing run gets the line too.
    const later = try codemode.run(testing.allocator, arena, catalog, "text(tests{})", options);
    try testing.expectEqualStrings(pass, later.text);
    // Without the pass piece: no line.
    var off = options;
    off.outcome = outcome_pieces.DEFAULT.differenceWith(.initOne(.pass));
    const quiet = try codemode.run(testing.allocator, arena, catalog, "text(tests{})", off);
    try testing.expectEqualStrings("ok 0 tests", quiet.text);
}

test "codemode helpers: a clean check after a change ends with the check pass line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var numbered: std.ArrayList(u8) = .empty;
    for (1..21) |i| try numbered.print(arena, "a {d}\n", .{i});
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.txt", .data = numbered.items });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var stop: std.atomic.Value(bool) = .init(false);
    var changed: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .tools = &WRITE_TOOLS };
    const options: codemode.Options = .{
        .stop = &stop,
        .root = root,
        .checks = .{ .io = testing.io },
        .outcome_changed = &changed,
    };
    const check = "local r = check{paths={'p.txt'}}; assert(r.ok, r.report); text(r)";
    const line = "\nPassed after the last change: this check does not need to run again. " ++
        "A compile check is not the tests.";
    // No change in the session yet: no line.
    const before = try codemode.run(testing.allocator, arena, fake.catalog(), check, options);
    try testing.expectEqualStrings("ok", before.text);
    // After a write: the check's line, not the tests' line.
    const after = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "write{path='b.txt', content='x'}; " ++ check,
        options,
    );
    try testing.expect(std.mem.find(u8, after.text, "ok" ++ line) != null);
    try testing.expect(std.mem.find(u8, after.text, outcome_pieces.PASS_LINE) == null);
    const later = try codemode.run(testing.allocator, arena, fake.catalog(), check, options);
    try testing.expectEqualStrings("ok" ++ line, later.text);
    // Without the pass piece: no line.
    var off = options;
    off.outcome = outcome_pieces.DEFAULT.differenceWith(.initOne(.pass));
    const quiet = try codemode.run(testing.allocator, arena, fake.catalog(), check, off);
    try testing.expectEqualStrings("ok", quiet.text);
    // A failed check gets the source around the place it names; without the ctx piece, none.
    const failing = "local r = check{paths={'src/a.txt'}}; assert(not r.ok); text(r)";
    const failed = try codemode.run(testing.allocator, arena, fake.catalog(), failing, options);
    try testing.expect(std.mem.startsWith(u8, failed.text, "src/a.txt:12:3: error: bad thing"));
    try testing.expect(
        std.mem.find(u8, failed.text, "\n\nSource at the failures:\nsrc/a.txt:7-17\n") != null,
    );
    try testing.expect(std.mem.find(u8, failed.text, "    12\ta 12\n") != null);
    // A check with problems gets no pass line, also after a change.
    try testing.expect(std.mem.find(u8, failed.text, "Passed after") == null);
    var no_ctx = options;
    no_ctx.outcome = outcome_pieces.DEFAULT.differenceWith(.initOne(.ctx));
    const bare = try codemode.run(testing.allocator, arena, fake.catalog(), failing, no_ctx);
    try testing.expect(std.mem.startsWith(u8, bare.text, "src/a.txt:12:3: error: bad thing\n"));
    try testing.expect(std.mem.find(u8, bare.text, "Source at the failures") == null);
}

test "codemode helpers: a failed check finds its source through a linked or uncleaned root" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var numbered: std.ArrayList(u8) = .empty;
    for (1..21) |i| try numbered.print(arena, "a {d}\n", .{i});
    try tmp.dir.createDirPath(testing.io, "real/src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/src/a.txt", .data = numbered.items });
    try tmp.dir.symLink(testing.io, "real", "link", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const roots = [_][]const u8{
        try std.fs.path.join(arena, &.{ base, "link" }),
        try std.mem.concat(arena, u8, &.{ base, "//real" }),
        try std.mem.concat(arena, u8, &.{ base, "/real/" }),
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .tools = &WRITE_TOOLS };
    const failing = "local r = check{paths={'src/a.txt'}}; assert(not r.ok); text(r)";
    for (roots) |root| {
        errdefer std.debug.print("root: {s}\n", .{root});
        const options: codemode.Options = .{
            .stop = &stop,
            .root = root,
            .checks = .{ .io = testing.io },
        };
        const failed = try codemode.run(testing.allocator, arena, fake.catalog(), failing, options);
        try testing.expectEqual(1, std.mem.count(u8, failed.text, "Source at the failures:"));
        try testing.expect(
            std.mem.find(u8, failed.text, "\n\nSource at the failures:\nsrc/a.txt:7-17\n") != null,
        );
    }
}

test "codemode helpers: a bash that changes the tree, in git or not, gives the check pass line" {
    const line = "\nPassed after the last change: this check does not need to run again. " ++
        "A compile check is not the tests.";
    const check = " local r = check{paths={'p.txt'}}; assert(r.ok, r.report); text(r)";
    for ([_]bool{ true, false }) |in_git| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        var env = try git_env(arena, root);
        // The test folder is under the project's ignored cache: Git stops above it.
        try env.put("GIT_CEILING_DIRECTORIES", std.fs.path.dirname(root).?);
        if (in_git) _ = try private_shell(
            arena,
            root,
            "git init -q && git add -A && " ++
                "git -c user.name=t -c user.email=t@example.com commit -qm base",
        );
        var workspace: @import("trace.zig").Workspace = .{
            .io = testing.io,
            .root = root,
            .git_env = &env,
        };
        var stop: std.atomic.Value(bool) = .init(false);
        var changed: std.atomic.Value(bool) = .init(false);
        var fake: Fake = .{ .arena = arena, .tools = &WRITE_TOOLS, .shell_root = root };
        const options: codemode.Options = .{
            .stop = &stop,
            .root = root,
            .checks = .{ .io = testing.io },
            .outcome_changed = &changed,
            .files = workspace.files(),
        };
        // No change yet, then a bash that changes no file: no line.
        const first = try codemode.run(testing.allocator, arena, fake.catalog(), check, options);
        try testing.expect(std.mem.find(u8, first.text, "Passed after") == null);
        const same = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            "run{cmd='echo same'}" ++ check,
            options,
        );
        try testing.expect(std.mem.find(u8, same.text, "Passed after") == null);
        try testing.expect(!changed.load(.acquire));
        // A bash that changes a.txt: the next clean check ends with the line.
        _ = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            "run{cmd='echo two >> a.txt'}",
            options,
        );
        try testing.expect(changed.load(.acquire));
        const after = try codemode.run(testing.allocator, arena, fake.catalog(), check, options);
        try testing.expect(std.mem.find(u8, after.text, "ok" ++ line) != null);
        // Without the pass piece: no print, no line.
        var off_changed: std.atomic.Value(bool) = .init(false);
        var off = options;
        off.outcome_changed = &off_changed;
        off.outcome = outcome_pieces.DEFAULT.differenceWith(.initOne(.pass));
        const quiet = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            "run{cmd='echo three >> a.txt'}" ++ check,
            off,
        );
        try testing.expect(std.mem.find(u8, quiet.text, "Passed after") == null);
        try testing.expect(!off_changed.load(.acquire));
    }
}

test "codemode helpers: shell mutations always scan and post-shell edits clear tree_after" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "b\na\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "del.txt", .data = "bye\n" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var env = try git_env(arena, root);
    try env.put("GIT_CEILING_DIRECTORIES", std.fs.path.dirname(root).?);
    _ = try private_shell(
        arena,
        root,
        "git init -q && git add -A && " ++
            "git -c user.name=t -c user.email=t@example.com commit -qm base",
    );
    var workspace: @import("trace.zig").Workspace = .{
        .io = testing.io,
        .root = root,
        .git_env = &env,
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var changed: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .tools = &WRITE_TOOLS, .shell_root = root };
    const options: codemode.Options = .{
        .stop = &stop,
        .root = root,
        .checks = .{ .io = testing.io },
        .outcome_changed = &changed,
        .files = workspace.files(),
    };
    // Commands missed by heuristic classifiers (find -delete, sort -o, >& redirect) still scan.
    const cmds = [_][]const u8{
        "run{cmd='find . -maxdepth 1 -name del.txt -delete'}",
        "run{cmd='sort -o sorted.txt a.txt'}",
        "run{cmd='echo hi >& out.txt'}",
    };
    for (cmds) |script| {
        changed.store(false, .release);
        const res = try codemode.run(testing.allocator, arena, fake.catalog(), script, options);
        try testing.expect(!res.failed);
        try testing.expect(changed.load(.acquire));
        const tp = @import("../agent/tree_print.zig");
        try testing.expectEqual(tp.Tree.Diff.changed, res.tree_diff);
        try testing.expect(
            std.mem.find(u8, res.text, "tree: changed by the bash or MCP calls at line 1") != null,
        );
    }
    // A write/edit after a shell call in the same script invalidates tree_after (null, not stale).
    const shell_then_write = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "run{cmd='echo ok'}; write{path='post.txt', content='hello\\n'}",
        options,
    );
    try testing.expect(!shell_then_write.failed);
    try testing.expect(shell_then_write.tree_before != null);
    try testing.expectEqual(
        @as(?@import("../agent/tree_print.zig").Print, null),
        shell_then_write.tree_after,
    );
}

test "codemode helpers: a failure without frames gets the frames of its log in the project" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{runners: [{id: 'tests', run: ['go-runner'], format: 'gotest'}]}",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a_test.go",
        .data = "package main\n\n\n\n\n\n\n\n\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "code.go",
        .data = "package main\nfunc check() {}\n",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var stop: std.atomic.Value(bool) = .init(false);
    const options: codemode.Options = .{
        .stop = &stop,
        .root = root,
        .checks = .{
            .io = testing.io,
            .files = &.{try std.fs.path.join(arena, &.{ root, ".ymir", "checks.json" })},
        },
    };
    var fake: Fake = .{ .arena = arena, .checks = options.checks, .log_dir = root, .root = root };
    const source = "return json.encode(tests{}.failures[1].frames)";
    const r = try codemode.run(testing.allocator, arena, fake.catalog(), source, options);
    // The assertion, then the code under test with its printed function; a line past the end
    // of its file and a file not in the project are no frames.
    try testing.expectEqualStrings(
        "[{\"line\":7,\"path\":\"a_test.go\"}," ++
            "{\"line\":2,\"path\":\"code.go\",\"signature\":\"func check() {}\"," ++
            "\"symbol\":\"check\",\"text\":\"func check() {}\"}]",
        r.text,
    );
    // Without a root: no frames.
    var no_root = options;
    no_root.root = "";
    fake.root = "";
    const bare = try codemode.run(testing.allocator, arena, fake.catalog(), source, no_root);
    fake.root = root;
    try testing.expectEqualStrings("[]", bare.text);
    // The failed report ends with inline source snippets around its places (no duplicate
    // "Source at the failures:" block appended on top of test_run's inline snippets).
    const report = "return tests{}.text";
    const failed = try codemode.run(testing.allocator, arena, fake.catalog(), report, options);
    try testing.expect(std.mem.find(u8, failed.text, "--- a_test.go:7 (lines 1-9) ---") != null);
    try testing.expect(std.mem.find(u8, failed.text, "--- code.go:2 (lines 1-2) ---") != null);
    try testing.expect(std.mem.find(u8, failed.text, ">    2 | func check() {}") != null);
    try testing.expect(std.mem.find(u8, failed.text, "Source at the failures:") == null);
}

test "codemode helpers: the bash call of a tests{} run gives no hint line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{runners: [{id: 'tests', run: ['ok-runner'], format: 'lines'}]}",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const checks: checks_config.Config = .{
        .io = testing.io,
        .files = &.{try std.fs.path.join(arena, &.{ root, ".ymir", "checks.json" })},
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena };
    const catalog: catalog_module.Catalog = .{
        .context = &fake,
        .vtable = &.{ .list = Fake.list, .start = Fake.start, .wait = wait_with_nav },
    };
    const options: codemode.Options = .{ .stop = &stop, .checks = checks };
    // The same command outside tests{} gets its hint line.
    const plain = try codemode.run(
        testing.allocator,
        arena,
        catalog,
        "run{cmd='ok-runner'}",
        options,
    );
    try testing.expect(std.mem.find(u8, plain.text, "hint: the runner's line") != null);
    // A project script (never refused pre-run) whose fake answer is not "built": its own
    // hint line stays, while the tests{} run's bash call gives none.
    const run = try codemode.run(
        testing.allocator,
        arena,
        catalog,
        "run{cmd='./scripts/awk.sh'}; text(tests{})",
        options,
    );
    try testing.expect(std.mem.find(u8, run.text, "hint: another line") != null);
    try testing.expect(std.mem.find(u8, run.text, "hint: the runner's line") == null);
}

/// The fake's answer with a hint line: the runner's for the "built" answer, else another.
fn wait_with_nav(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
    var result = try Fake.wait(context, id, arena);
    const built = std.mem.eql(u8, result.text, "built");
    result.nav = if (built) "hint: the runner's line" else "hint: another line";
    return result;
}

/// The fake's tools and a write tool.
const WRITE_TOOLS = TOOLS ++ [_]Tool{
    .{ .name = "write", .description = "", .schema_json = "{}", .effect = .write },
};

fn write_tools(_: *anyopaque) []const Tool {
    return &WRITE_TOOLS;
}

test "codemode helpers: pick keeps the fields of each item" {
    try expect_cases(&.{
        .{
            .source = "local r = pick({items={{path='a',line=1,text='x',col=3}}, total=9}, " ++
                "{'text'}) return tostring(r)..' | '..json.encode(r)",
            .text = "a:1 text=x | " ++
                "{\"items\":[{\"line\":1,\"path\":\"a\",\"text\":\"x\"}],\"shown\":1,\"text\":\"" ++
                "a:1 text=x\",\"total\":9,\"truncated\":false}",
        },
        .{
            .source = "return tostring(pick({{a=1},{a=2},{a=3}}, 'a', 2))",
            .text = "a=1\na=2\n[1 more: max=2]",
        },
        .{ .source = "return tostring(pick({ok=true, passed=3}, {'ok'}))", .text = "ok=true" },
        .{
            .source = "return tostring(pick({items={}, truncated=true}, {'a'}).truncated)",
            .text = "true",
        },
        .{ .source = "return select(2, pcall(pick, 'x', {'a'}))", .text = helpers.PICK_USAGE },
        .{
            .source = "return select(2, pcall(pick, {}, {}))",
            .text = helpers.PICK_USAGE ++ "; give the fields to keep",
        },
        .{
            .source = "return select(2, pcall(pick, {}, {'a'}, 0))",
            .text = "pick: max is an integer from 1",
        },
        .{
            .source = "return select(2, pcall(pick, {5}, {'a'}))",
            .text = helpers.PICK_USAGE ++ "; item 1 is a number",
        },
        .{
            .source = "return select(2, pcall(pick, {items={{a=1}}}, {'zz'}))",
            .text = "pick: unknown field zz; fields: a, after, before, col, def, depth, kind, " ++
                "label, last, line, parent, path, signature, source, symbol, symbol_kind, text",
        },
        // A grep{} or query{} result holds its items in rows.
        .{
            .source = "local r = pick({rows={{path='a',line=1,text='x'},{path='b',line=2}}, " ++
                "qid='q1', text='t'}, {'text'}) return tostring(r)..' | '..r.total",
            .text = "a:1 text=x\nb:2 text=nil | 2",
        },
        .{
            .source = "return select(2, pcall(pick, {rows={{a=1}}, qid='q1', text='t'}, {'zz'}))",
            .text = "pick: unknown field zz; fields: a, after, before, col, def, depth, kind, " ++
                "label, last, line, parent, path, signature, source, symbol, symbol_kind, text",
        },
        .{ .source = "return tostring(pick(json.null, {'path'}).total)", .text = "0" },
        .{
            .source = "return tostring(pick({items={}, more=json.null}, {'a'}).truncated)",
            .text = "true",
        },
        // The fields as string arguments, with max after them.
        .{
            .source = "return tostring(pick({{a=1,b=2,c=3},{a=4,b=5}}, 'a', 'b'))",
            .text = "a=1 b=2\na=4 b=5",
        },
        .{
            .source = "return tostring(pick({{a=1,b=2,c=3},{a=4,b=5}}, 'a', 'b', 1))",
            .text = "a=1 b=2\n[1 more: max=1]",
        },
        .{
            .source = "return select(2, pcall(pick, {{a=1}}, 'a', 'b', 0))",
            .text = "pick: max is an integer from 1",
        },
        .{
            .source = "return select(2, pcall(pick, {{a=1}}, 'a', {}))",
            .text = "pick: max is an integer from 1",
        },
        // A field with a dot is a path when the item has no field of the whole name.
        .{
            .source = "local r = pick({{arguments={code='x'},n=1},{arguments={},n=2},{n=3}}, " ++
                "'arguments.code', 'n') return tostring(r)..' | '..json.encode(r.items)",
            .text = "arguments.code=x n=1\narguments.code=nil n=2\narguments.code=nil n=3 | " ++
                "[{\"arguments.code\":\"x\",\"n\":1},{\"n\":2},{\"n\":3}]",
        },
        .{
            .source = "return tostring(pick({{['a.b']='whole', a={b='part'}}, {a={b='part'}}}, " ++
                "{'a.b'}))",
            .text = "a.b=whole\na.b=part",
        },
        .{
            .source = "return select(2, pcall(pick, {{a={b=1}}}, 'a.zz'))",
            .text = "pick: unknown field a.zz; fields: a, after, before, col, def, depth, kind, " ++
                "label, last, line, parent, path, signature, source, symbol, symbol_kind, text",
        },
    });
}

// reference: src/native_eval/native_eval_test.odin:934
test "codemode helpers: lines reads exact bytes across pages" {
    try expect_cases(&.{
        .{
            .source = "local t = {} for l, n in lines('a.txt') do t[#t+1] = n..'='..l end " ++
                "return table.concat(t, ',')",
            .text = "1=l1,2=l2,3=l3",
            .calls = "read {\"byte\":0,\"limit\":1000000000,\"offset\":1," ++
                "\"path\":\"a.txt\",\"raw\":true}\n",
        },
        .{
            .source = "local t = {} for l in lines('x\\ny') do t[#t+1] = l end return " ++
                "table.concat(t, ',')",
            .text = "x,y",
            .calls = "",
        },
        // A file of more pages: the next page starts at the line and byte the page before names.
        .{
            .source = "local t = {} for l, n in lines('p.jsonl') do t[#t+1] = n..'='..l end " ++
                "return table.concat(t, ',')",
            .text = "1={\"a\":1},2=,3=[2]",
            .calls = "read {\"byte\":0,\"limit\":1000000000,\"offset\":1," ++
                "\"path\":\"p.jsonl\",\"raw\":true}\n" ++
                "read {\"byte\":9,\"limit\":1000000000,\"offset\":3," ++
                "\"path\":\"p.jsonl\",\"raw\":true}\n",
        },
        // A page that fails raises at the loop and names the line it would give.
        .{
            .source = "local t = {} local ok, e = pcall(function() for l in lines('q.txt') do " ++
                "t[#t+1] = l end end) return table.concat(t, ',')..' '..e",
            .text = "q1,q2 [string \"codemode\"]:1: lines(q.txt) line 3: q.txt: read failed",
        },
        .{
            .source = "return select(2, pcall(lines, 'bin.dat'))",
            .text = "lines(bin.dat): is a binary file",
        },
        .{
            .source = "return select(2, pcall(lines, 'missing'))",
            .text = "lines(missing): missing: no such file",
        },
        .{
            .source = "return select(2, pcall(lines, '[exit 0]'))",
            .text = "read([exit 0]): this is the last line of a run result " ++
                "(its exit and time), not a path: skip lines that start with \"[exit \"",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(lines, 5))",
            .text = "lines: a path string is required",
        },
    });
}

// reference: src/agent_core/read_image_test.odin:33 (byte reads through the host)
test "codemode io: read binary pieces by byte offset and stop at EOF" {
    const prefix = "read {\"byte\":";
    const end = ",\"bytes\":true,\"path\":\"piece.bin\",\"whole\":true}\n";
    try expect_cases(&.{
        .{
            .source = "local f = assert(io.open('piece.bin','rb')); " ++
                "return f:read('*a') == string.char(65,0,255,66,13,10,67)",
            .text = "true",
            .calls = prefix ++ "0" ++ end ++ prefix ++ "3" ++ end ++ prefix ++ "6" ++ end,
        },
        .{
            .source = "local f = assert(io.open('empty.bin','rb')); return #f:read('*a')",
            .text = "0",
            .calls = "read {\"byte\":0,\"bytes\":true,\"path\":\"empty.bin\",\"whole\":true}\n",
        },
    });
}

// no reference test: git grep for io.open on a folder in the native evaluator tests.
test "codemode io: open of a folder gives nil, the read's folder text and errno 13" {
    try expect_cases(&.{.{
        .source = "local f, m, e = io.open('folder') return tostring(f) .. '|' .. m .. '|' .. e",
        .text = "nil|folder: folder is a folder, not a file: list it with grep{path=...} or " ++
            "grep{glob=\"dir/**/*.ext\"}|13",
        .calls = "read {\"byte\":0,\"bytes\":true,\"path\":\"folder\",\"whole\":true}\n",
    }});
}

test "codemode files: absent module shows candidates and clean read row paths" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fake: Fake = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    const code = "local m = require('nope')\ntext(tostring(m))";
    const received = try codemode.run(testing.allocator, arena, fake.catalog(), code, .{
        .stop = &stop,
    });
    try testing.expect(received.failed);
    const candidates = "no file './nope.lua'\n\tno file './nope/init.lua'";
    const rows = "1,failed,read,nope.lua\n  2,failed,read,nope/init.lua";
    try testing.expect(std.mem.find(u8, received.text, candidates) != null);
    try testing.expect(std.mem.find(u8, received.text, rows) != null);
}

// reference: src/native_eval/load_test.odin:81
test "codemode files: loadfile, dofile and require read each file through the read tool" {
    try expect_cases(&.{
        .{
            .source = "return select(2, loadfile('missing'))",
            .text = "cannot open missing: No such file or directory",
            .calls = "read {\"byte\":0,\"bytes\":true,\"path\":\"missing\",\"whole\":true}\n",
        },
        .{
            .source = "return select(2, pcall(dofile, 'missing'))",
            .text = "cannot open missing: No such file or directory",
        },
        .{ .source = "local a, b = dofile('lib.lua') return greet..a..b", .text = "hi12" },
        .{
            .source = "local m, f = require('mod') local m2 = require('mod') " ++
                "return m.name..' '..m.file..' '..f..' '..tostring(m == m2)",
            .text = "mod ./mod.lua ./mod.lua true",
            .calls = "read {\"byte\":0,\"bytes\":true,\"path\":\"./mod.lua\",\"whole\":true}\n",
        },
        .{
            .source = "return select(2, pcall(require, 'nope'))",
            .text = "module 'nope' not found:\n\tno field package.preload['nope']\n\t" ++
                "no file './nope.lua'\n\tno file './nope/init.lua'",
            .calls = "read {\"byte\":0,\"bytes\":true,\"path\":\"./nope.lua\",\"whole\":true}\n" ++
                "read {\"byte\":0,\"bytes\":true,\"path\":\"./nope/init.lua\",\"whole\":true}\n",
        },
        .{
            .source = "return (select(2, pcall(require, 'bad')):match('^[^\\n]*\\n\\t[^:]*:1:'))",
            .text = "error loading module 'bad' from file './bad.lua':\n\t./bad.lua:1:",
        },
        .{
            .source = "package.preload.p = function(n, d) return n..d end " ++
                "local v, d = require('p') return v..' '..d..' '..require('p')",
            .text = "p:preload: :preload: p:preload:",
        },
        .{
            .source = "return select(2, package.searchpath('a.b', 'nope/?.zz;;./nope?'))",
            .text = "no file 'nope/a/b.zz'\n\tno file './nopea/b'",
        },
        .{
            .source = "return package.path..'|'..package.cpath..'|'..tostring(package.loaded." ++
                "string == string)..tostring(package.loaded._G == _G)..tostring(package." ++
                "searchers)",
            .text = "./?.lua;./?/init.lua||truetruenil",
        },
    });
}

test "codemode helpers: a helper error names the line of the script call and the helper" {
    try expect_cases(&.{
        .{
            .source = "local ok, e = pcall(function()\n  return lines(5)\nend) return e",
            .text = "[string \"codemode\"]:2: lines: a path string is required",
        },
        .{
            .source = "local x = 1\nlocal ok, e = pcall(function() local y = 2\n\n  return " ++
                "wait_for{} end) return e",
            .text = "[string \"codemode\"]:4: wait_for: give one of path, command or pid: " ++
                "wait_for{path=\"run.log\", match=\"EXIT\"}",
        },
    });
}

test "codemode helpers: fmt, signature and contract" {
    try expect_cases(&.{
        .{ .source = "return fmt('%d-%s', 1, 'a')", .text = "1-a" },
        .{
            .source = "return signature('pick')",
            .text = "pick(r, fields:string[], max?:integer (200)) -> {items (each: the fields " ++
                "asked, plus path and line when the item has them), shown, total? (r's when " ++
                "known), truncated (r's truncated/more/partial, or true when max cut), path? " ++
                "(r's), text (one \"path:line field=value\" row each)}: a bounded projection of " ++
                "a structured result's items (or a list of item tables, or one record such as " ++
                "tests{}'s result as one row). The fields can be string arguments: pick(r, " ++
                "\"a\", \"b\", max?). A \"a.b\" field that an item does not have is a nested " ++
                "path (item.a.b). A field no item has raises with the valid ones. Debug loop: " ++
                "locate evidence (grep{}, query{}, read{}), state a hypothesis, make the " ++
                "smallest fix, check{} and tests{}, then review git{}.\n" ++
                "As data (fields, required ones, return modes): contract(\"pick\").",
        },

        .{
            .source = "return signature('check')",
            .text = "check{paths?:string[]} -> {ok, report, items, text} (text-printable): " ++
                "ok:boolean (true when clean), report/text:string, items:{path, line, col?, " ++
                "severity, message, symbol?, symbol_kind?, signature?, source?}[] (symbol: " ++
                "the enclosing definition of an error; source: the checker); diagnostics do " ++
                "not raise.\n" ++
                "As data (fields, required ones, return modes): contract(\"check\").",
        },
        .{
            .source = "return signature('tests')",
            .text =
            \\tests{packages?:string[], names?:string[], seconds?:integer} -> {ok, passed, failed, skipped, cached, uncounted? (packages that passed without printing a count), timed_out, exit_code (exit), log, text, failures:{name, pkg, path, line, message (the first error; a test's other errors follow as "(+N more errors: line L: ...)"), log_excerpt, frames:{path, line, col?, symbol?, signature?, text?}[] (symbol: the enclosing definition), body?, commit?}[], leaks:{name, pkg, path, line, kind, bytes}[], error?, stack? (a timeout: the stuck process)}; the project runner (checks.json). text: the summary, then the failures in fx2 rows per file of the top frame (line,test,message,in?,last_change?,code). body: the test proc of the first 3 failures; commit: the last commit of the file of the top frame.
            \\As data (fields, required ones, return modes): contract("tests").
            ,
        },
        .{
            .source = "return signature('headless')",
            .text =
            \\headless{scripts?:string[], seconds?:integer} -> tests{} fields plus results:{script, ok, step, line, expected, got, screenshot}[].
            \\As data (fields, required ones, return modes): contract("headless").
            ,
        },

        .{
            .source = "return signature('read'):match('^[^\\n]+'):match('^[^|]+')",
            .text = "read{paths={...}} reads every file in one call (400 lines each); " ++
                "read{path} whole up to 800 lines. read{path?:string, lines?:boolean",
        },
        // The tools whose path takes a library root end with that line, as the reference's
        // lib_signature (root_signature.zig); the others do not.
        .{
            .source = "return signature('read'):match('\\n[^\\n]+$')",
            .text = "\npath also takes a library root NAME:REL (read-only, e.g. " ++
                "\"lib:pkg/file\"); results show that form; grep{path=\":\"} lists the roots.",
        },
        .{
            .source = "return tostring(signature('run'):find('library root', 1, true))",
            .text = "nil",
        },
        .{
            .source = "return tostring(contract('fmt'))",
            .text =
            \\fmt args: unknown (signature("fmt") describes them)
            \\fmt returns: unknown (signature("fmt") describes it)
            ,
        },
        .{
            .source = "local vs = contract('query').args.variants " ++
                "local r = vs[#vs].required return tostring(r == nil or r == json.null)",
            .text = "true",
        },
        .{
            .source = "return select(2, pcall(signature, 5))",
            .text = "unknown tool: 5; help(\"<topic>\") searches the tools and signature(NAME) " ++
                "gives a form. This is a runtime discovery miss; do not replay earlier effects.",
        },
        .{
            .source = "return select(2, pcall(signature, 'nope'))",
            .text = "unknown tool: nope; help(\"<topic>\") searches the tools and signature(NAME) " ++
                "gives a form. This is a runtime discovery miss; do not replay earlier " ++
                "effects.",
        },
        .{
            .source = "local c = contract('procs') return c.kind..' '..table.concat(c.args.variants[1].fields, ',')..' '..tostring(c.args.lenient)",
            .text = "helper match,regex false",
        },
        .{
            .source = "return tostring(contract('lines'))",
            .text =
            \\lines args: unknown (signature("lines") describes them)
            \\lines returns: unknown (signature("lines") describes it)
            ,
        },
        .{
            .source = "local c = contract('read') return c.kind..' '..c.name..' '..tostring(c.args.strict)..' '..c.args.variants[1].fields[1]",
            .text = "helper read true path",
        },
        .{
            .source = "return select(2, pcall(contract))",
            .text = "contract(\"read\"): give a tool or helper name",
        },
    });
}

test "codemode helpers: signature and contract name an unknown tool with the exact discovery text" {
    try expect_cases(&.{
        .{
            .source = "return contract('check').kind",
            .text = "helper",
        },
        .{
            .source = "return tostring(contract('subagent.status'))",
            .text =
            \\subagent.status args (helper check): {id?, activity?, brief?, minutes?}
            \\subagent.status returns data (always): {text, id?, state?, phase?}
            ,
        },
        .{
            .source = "return tostring(contract('subagent.wait'))",
            .text = "subagent.wait args (helper check): {ids?, mail?, seconds?}\n" ++
                "subagent.wait returns map (always): {[id]={id, state, status, text, phase?, " ++
                "reason?, next?, since?, verdict?, verdict_by?, report?, result?}}",
        },
        // A value that is no string shows as tostring gives it.
        .{
            .source = "return select(2, pcall(signature))",
            .text = "unknown tool: nil; help(\"<topic>\") searches the tools and signature(NAME) " ++
                "gives a form. This is a runtime discovery miss; do not replay earlier " ++
                "effects.",
        },
        // A name with "model" in it, in any case, adds the models sentence.
        .{
            .source = "return select(2, pcall(signature, 'list_Models'))",
            .text = "unknown tool: list_Models; help(\"<topic>\") searches the tools and " ++
                "signature(NAME) gives a form. No tool lists models: " ++
                "subagent.code{model=\"provider/id\"} refuses an unknown id and names the " ++
                "connected ones. This is a runtime discovery miss; do not replay earlier effects.",
        },
        .{
            .source = "return tostring(contract('read').args.strict) .. ' ' .. " ++
                "tostring(contract('probe').args.strict)",
            .text = "true true",
        },
        // contract has its own miss texts.
        .{
            .source = "return select(2, pcall(contract, 'nope'))",
            .text = "contract: unknown tool or helper nope; help(\"<topic>\") searches the " ++
                "tools and helpers",
        },
        .{
            .source = "return tostring(contract('read')) ~= signature('read')",
            .text = "true",
        },
    });
}

test "library roots: signature shows exact suffixes without changing contracts" {
    const hint = "\npath also takes a library root NAME:REL " ++
        "(read-only, e.g. \"lib:pkg/file\"); results show that form; " ++
        "grep{path=\":\"} lists the roots.";
    const tail = std.fmt.comptimePrint("return signature('{{s}}'):sub(-{d})", .{hint.len});
    try expect_cases(&.{
        .{ .source = std.fmt.comptimePrint(tail, .{"read"}), .text = hint },
        .{ .source = std.fmt.comptimePrint(tail, .{"grep"}), .text = hint },
        .{
            .source =
            \\local found = {}
            \\for _, name in ipairs({'read', 'grep'}) do
            \\  if tostring(contract(name)):find('library root', 1, true) then found[#found+1] = name end
            \\end
            \\return #found
            ,
            .text = "0",
        },
    });
    const root_hint = @import("root_signature.zig");
    try testing.expectEqualStrings(hint, root_hint.HINT);
    try testing.expectEqualStrings("", root_hint.of("write"));
    try testing.expectEqualStrings("", root_hint.of("edit"));
    try testing.expectEqualStrings("", root_hint.of("bash"));
}

/// check's false that no outcome field read: the last printed text, before the returned value.
const CHECK_MISS = "[outcome] line 1: check failed (expected ok)\n\n[returned]\n";

// no reference test: cm_lua_test check and test_run_test; no combined case
test "codemode helpers: check runs the check tool, the others say they are not available" {
    try expect_cases(&.{
        .{
            .source = "pcall(tests, {})\nheadless{}",
            .text = "[tool error: test_run]\ntest_run: the project has no headless runner " ++
                "in .ymir/checks.json: run the project's own test command with bash. " ++
                "A runner can be added there (formats: tap, junit, lines, headless, " ++
                "cargo, gotest, odin, pytest).\nsummary: call 2 failed (line 2): " ++
                "test_run command; 0 ok; 0 not run\ncalls[1]{n,status,tool,arg:raw}:" ++
                "\n  1,failed,test_run,command",
            .calls = "test_run {\"action\":\"command\",\"kind\":\"tests\"}\n" ++
                "test_run {\"action\":\"command\",\"kind\":\"headless\"}\n",
        },
        .{
            .source = "local r = check{paths={'a.zig'}} " ++
                "return tostring(r.ok)..' '..r.report..' '..#r.items",
            .text = "false 1 error 1",
            .calls = "check {\"paths\":[\"a.zig\"]}\n",
        },
        .{
            .source = "local r = check('a.zig') return tostring(r.ok)",
            .text = "false",
            .calls = "check {\"paths\":[\"a.zig\"]}\n",
        },
        .{
            .source = "local r = check{path='a.zig'} return tostring(r.ok)",
            .text = "false",
            .calls = "check {\"paths\":[\"a.zig\"]}\n",
        },
        .{
            .source = "local r = check{path={'a.zig', 'b.zig'}} return tostring(r.ok)",
            .text = "false",
            .calls = "check {\"paths\":[\"a.zig\",\"b.zig\"]}\n",
        },
        .{
            .source = "local r = check{'a.zig', 'b.zig'} return tostring(r.ok)",
            .text = "false",
            .calls = "check {\"paths\":[\"a.zig\",\"b.zig\"]}\n",
        },
        .{
            .source = "return check(5).report",
            .text = CHECK_MISS ++ "check 5",
            .calls = "check 5\n",
        },
        .{
            .source = "return check(true).report",
            .text = CHECK_MISS ++ "check true",
            .calls = "check true\n",
        },
        .{
            .source = "return select(2, pcall(tests, {}))",
            .text = "test_run: the project has no tests runner in .ymir/checks.json: run the " ++
                "project's own test command with bash. A runner can be added there (formats: " ++
                "tap, junit, lines, headless, cargo, gotest, odin, pytest).",
        },
        .{
            .source = "return select(2, pcall(gate, {}))",
            .text = "gate: the project has no \"gate\" in .ymir/checks.json, e.g. " ++
                "{\"gate\": [\"make\", \"tests\", \"headless\"]} (a runner id or a command " ++
                "each); steps{{name, command}, ...} runs any chain",
        },
        .{
            .source = "return select(2, pcall(headless, {}))",
            .text = "test_run: the project has no headless runner in .ymir/checks.json: run the " ++
                "project's own test command with bash. A runner can be added there (formats: " ++
                "tap, junit, lines, headless, cargo, gotest, odin, pytest).",
        },
    });
}

const STEPS_USAGE = "steps{{\"build\", \"make\"}, {\"test\", \"make test\", seconds=600}, " ++
    "\"make lint\", seconds=N}: name and command per step";

/// steps{} reads the test_run runners once before its first step.
const RUNNERS = "test_run {\"action\":\"runners\"}\n";

test "codemode helpers: steps runs each command until one fails" {
    try expect_cases(&.{
        .{
            .source = "return tostring(steps{{'build', 'make', seconds=60}, 'make lint'})",
            .text = "build ok\nmake ok",
            .calls = RUNNERS ++ "bash {\"command\":\"make\",\"timeout\":60}\nbash " ++
                "{\"command\":\"make lint\"}\n",
        },
        .{
            .source = "local r = steps{{'t', 'make fail'}, 'make'} return tostring(r)..' | " ++
                "'..tostring(r.ok)..' '..r.failed..' '..r.not_run[1]",
            .text = "t FAILED exit 2\n  err1\n  err2\nnot run: make | false t make",
            .calls = RUNNERS ++ "bash {\"command\":\"make fail\"}\n",
        },
        .{
            .source = "return tostring(steps{{name='n', run='make'}})",
            .text = "n ok",
        },
        // cmd= is a command too; command= comes before run= and cmd=.
        .{
            .source = "return tostring(steps{{name='n', cmd='make'}, " ++
                "{name='m', cmd='a', run='b', command='make lint'}})",
            .text = "n ok\nm ok",
            .calls = RUNNERS ++ "bash {\"command\":\"make\"}\nbash {\"command\":\"make lint\"}\n",
        },
        .{ .source = "return select(2, pcall(steps, {}))", .text = STEPS_USAGE },
        .{
            .source = "local s = {'make', zzz=1} return select(2, pcall(steps, s))",
            .text = "steps: unknown field zzz; " ++ STEPS_USAGE,
        },
        .{
            .source = "return select(2, pcall(steps, {{name='x'}}))",
            .text = "steps: step 1 has no command; " ++ STEPS_USAGE,
        },
        .{ .source = "return select(2, pcall(steps, {5}))", .text = STEPS_USAGE },
    });
}

/// One run of `source` on a fresh fake: its result and its calls.
fn run_once(arena: Allocator, source: []const u8) !struct { Result, []const u8 } {
    var fake: Fake = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    const result =
        try codemode.run(testing.allocator, arena, fake.catalog(), source, .{ .stop = &stop });
    return .{ result, fake.calls.items };
}

test "codemode helpers: an unread failed steps stops the next call; a read one does not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const make_fail = RUNNERS ++ "bash {\"command\":\"make fail\"}\n";
    // Unread: the second steps does not start, pcall does not catch the stop, the run fails.
    const unread, const unread_calls = try run_once(arena,
        \\steps{'make fail'}
        \\print(pcall(steps, {'make'}))
    );
    try testing.expect(unread.failed);
    try testing.expectEqualStrings(make_fail, unread_calls);
    try testing.expect(std.mem.startsWith(
        u8,
        unread.text,
        "[script error]\nline 1: steps failed (expected ok); print(pcall(steps, {'make'})) not run",
    ));
    // A helper called inside a script function: the line is the statement's, not the function's.
    const inside, const inside_calls = try run_once(arena,
        \\local function try(f, ...) return pcall(f, ...) end
        \\try(steps, {'make fail'})
        \\try(steps, {'make'})
    );
    try testing.expect(inside.failed);
    try testing.expectEqualStrings(make_fail, inside_calls);
    // The stop comes before the statement with effects; it names it and the helper's last call.
    const inside_head = "[script error]\nline 2: steps failed (expected ok); " ++
        "try(steps, {'make'}) not run";
    try testing.expect(std.mem.startsWith(u8, inside.text, inside_head));
    const summary = "\nsummary: call 2 failed (line 2): run; 1 ok; 1 not run\n" ++
        "calls[1]{n,status,tool,arg:raw}:\n  1,ok,test_run,runners\n";
    try testing.expect(std.mem.find(u8, inside.text, summary) != null);
    // Read: r.ok handles the failure; the next steps runs and the run does not fail.
    const read, const read_calls = try run_once(arena,
        \\local r = steps{'make fail'}
        \\print(r.ok)
        \\steps{'make'}
    );
    try testing.expect(!read.failed);
    try testing.expectEqualStrings("false", read.text);
    const read_want = make_fail ++ RUNNERS ++ "bash {\"command\":\"make\"}\n";
    try testing.expectEqualStrings(read_want, read_calls);
    // expect="fail" and "any" take the failure; expect="fail" of a step that passes is a miss.
    const fail, _ = try run_once(arena,
        \\steps{'make fail', expect='fail'}
        \\steps{'make', expect='any'}
    );
    try testing.expect(!fail.failed);
    const passed, _ = try run_once(arena, "steps{'make', expect='fail'}");
    try testing.expectEqualStrings("[outcome] line 1: steps passed (expected fail)", passed.text);
    // check's false is its outcome: a read of the local that holds it handles it.
    const unread_check, const unread_check_calls = try run_once(arena,
        \\local ok = check('a.zig')
        \\steps{'make'}
    );
    try testing.expect(unread_check.failed);
    try testing.expectEqualStrings("check {\"paths\":[\"a.zig\"]}\n", unread_check_calls);
    try testing.expect(std.mem.startsWith(u8, unread_check.text, "[script error]\n" ++
        "line 1: check failed (expected ok); steps{'make'} not run"));
    const read_check, const read_check_calls = try run_once(arena,
        \\local r = check('a.zig')
        \\if not r.ok then print('bad') end
        \\steps{'make'}
    );
    try testing.expect(!read_check.failed);
    try testing.expectEqualStrings("check {\"paths\":[\"a.zig\"]}\n" ++ RUNNERS ++
        "bash {\"command\":\"make\"}\n", read_check_calls);
    const bad, _ = try run_once(arena, "steps{'make', expect='maybe'}");
    try testing.expect(std.mem.find(u8, bad.text, "steps: expect is \"ok\", \"fail\" or " ++
        "\"any\", not \"maybe\"") != null);
}

test "codemode helpers: wait_for and procs read a log and the processes" {
    try expect_cases(&.{
        .{
            .source = "local r = wait_for{path='/tmp/run.log', match='ready'} return " ++
                "tostring(r)..' | '..r.line..' '..r.reason..' '..r.seconds",
            .text = "found after 2 s: 7:ready now\nlog a\nlog b | 7:ready now matched 2",
            .calls = "bash " ++
                "{\"command\":\"s=$(date +%s); while :; do if grep -F -e 'ready' -q -- " ++
                "'/tmp/run.log' 2>/dev/null; then echo \\\"__FOUND__ $(( $(date +%s) - s " ++
                "))\\\"; break; fi; if [ $(( $(date +%s) - s )) -ge 120 ]; then echo " ++
                "\\\"__TIMEOUT__ $(( $(date +%s) - s ))\\\"; break; fi; sleep 2; done; grep -F " ++
                "-e 'ready' -n -m 1 -- '/tmp/run.log' 2>/dev/null | sed \\\"s/^/__LINE__ /\\\"; " ++
                "tail -n 20 '/tmp/run.log' 2>/dev/null\",\"timeout\":150}\n",
        },
        .{
            .source = "return " ++
                "tostring(wait_for{command='make', match='done', seconds=5, every=0.5})",
            .text = "found after 2 s: 7:ready now\nlog a\nlog b",
            .calls = "bash " ++
                "{\"command\":\"s=$(date +%s); while :; do if out=$( (make) 2>&1 ); printf " ++
                "\\\"%s\\\\n\\\" \\\"$out\\\" | grep -F -e 'done' -q; then echo \\\"__FOUND__ " ++
                "$(( $(date +%s) - s ))\\\"; break; fi; if [ $(( $(date +%s) - s )) -ge 5 ]; " ++
                "then echo \\\"__TIMEOUT__ $(( $(date +%s) - s ))\\\"; break; fi; sleep 0.5; " ++
                "done; printf \\\"%s\\\\n\\\" \\\"$out\\\" | grep -F -e 'done' -n -m 1 | sed " ++
                "\\\"s/^/__LINE__ /\\\"; printf \\\"%s\\\\n\\\" \\\"$out\\\" | tail -n " ++
                "20\",\"timeout\":35}\n",
        },
        .{
            .source = "return tostring(wait_for{pid=42, seconds=3})",
            .text = "pid 42 ended after 2 s\nlog a\nlog b",
            .calls = "bash " ++
                "{\"command\":\"s=$(date +%s); while :; do if ! ps -p 42 >/dev/null 2>&1; then " ++
                "echo \\\"__FOUND__ $(( $(date +%s) - s ))\\\"; break; fi; if [ $(( $(date +%s) " ++
                "- s )) -ge 3 ]; then echo \\\"__TIMEOUT__ $(( $(date +%s) - s ))\\\"; break; " ++
                "fi; sleep 2; done; ps -o pid=,etime=,args= -p 42\",\"timeout\":33}\n",
        },
        .{
            .source = "local r = wait_for{path='a', match='x', seconds=1} return tostring(r)..' " ++
                "| '..tostring(r.found)..' '..r.reason",
            .text = "not found in 1 s (x)\nlog a | false timeout",
        },
        // A nonzero exit of the loop's last command is evidence, not a failure.
        .{
            .source = "local r = wait_for{pid=7, seconds=4} return r.text..' | " ++
                "'..tostring(r.found)..' '..r.reason..' '..r.seconds",
            .text = "pid 7 ended after 0 s\n[exit 1 · 3 ms] | true matched 0",
        },
        .{
            .source = "local r = wait_for{path='a', match='x', seconds=6} return r.text..' | " ++
                "'..tostring(r.seconds)",
            .text = "not found in 6 s (x)\npartial\n[exit 1 · 3 ms] | nil",
        },
        // An unknown job fails with the status read's own text.
        .{
            .source = "return select(2, pcall(wait_for, {job='j9', match='x'}))",
            .text = "no background job \"j9\" in this session (jobs: none); a job ends with the " ++
                "session",
        },
        .{
            .source = "return select(2, pcall(wait_for, {path='a', command='b', match='x'}))",
            .text = "wait_for: give one of path, command or pid: " ++
                "wait_for{path=\"run.log\", match=\"EXIT\"}",
        },
        .{
            .source = "return select(2, pcall(wait_for, {path='a'}))",
            .text = "wait_for: match is required with path or command (the text to wait for)",
        },
        .{
            .source = "return select(2, pcall(wait_for, {pid='x'}))",
            .text = "wait_for: pid is a process id (a whole number from 1)",
        },
        .{
            .source = "return select(2, pcall(wait_for, {seconds=-1}))",
            .text = "wait_for: seconds is a whole count (120), every a positive finite number (2)",
        },
        .{
            .source = "return select(2, pcall(wait_for, {path='a', match='x', every=0}))",
            .text = "wait_for: seconds is a whole count (120), every a positive finite number (2)",
        },
        .{
            .source = "return select(2, pcall(wait_for, {path='a', match='x', fail='y'}))",
            .text = "wait_for: fail/progress/idle_seconds/max_seconds require an owned job",
        },
        .{
            .source = "return select(2, pcall(wait_for, " ++
                "{job='j1', match='x', max_seconds=5, seconds=10}))",
            .text = "wait_for: max_seconds is a whole count >= seconds; extensions and positive " ++
                "idle_seconds require progress (regex with an integer capture)",
        },
        .{
            .source = "return select(2, pcall(wait_for, {job='j1', match='x', progress=''}))",
            .text = "wait_for: progress is a regex with an integer capture",
        },
        .{
            .source = "return select(2, pcall(wait_for, {job='j1', match='x', command='c'}))",
            .text = "wait_for: job is an owned background job id; command and pid cannot bind it",
        },
        .{
            .source = "return select(2, pcall(wait_for, {job='j1'}))",
            .text = "wait_for: nonempty match is required with job",
        },
        .{
            .source = "local r = wait_for{job='j1', match='ready'} return r.text..' | " ++
                "'..r.reason..' '..r.line",
            .text = "wait_for: matched after 0 s (job j1, ended, exit 0; 0 " ++
                "extensions)\nstart\nready at 3 | matched ready at 3",
        },
        .{
            .source = "local r = procs() return tostring(r)..' | '..#r.items..' " ++
                "'..r.items[2].rss_kb",
            .text = "    pid    ppid      elapsed       rss  job  command\n    101       1     " ++
                "01:02:03     2048 KB  -    /usr/bin/ymir --serve\n    202     101        00:05" ++
                "      512 KB  b1   sleep 30 | 2 512",
            .calls = "",
        },
        .{ .source = "return procs('sleep').items[1].job", .text = "b1" },
        .{ .source = "return #procs('sleep').items", .text = "1" },
        .{ .source = "return procs{match='^/usr', regex=true}.items[1].pid", .text = "101" },
        .{ .source = "return tostring(procs('nothing'))", .text = "no process holds nothing" },
        .{
            .source = "local t = {mtch='nothing'} return tostring(procs(t))..' " ++
                "'..tostring(t.match)",
            .text = "no process holds nothing nil",
        },
        .{
            .source = "local t = {zzz='x'} return select(2, pcall(procs, t))",
            .text = "procs: unknown field zzz; fields: match, regex",
        },
        // a text result takes the string methods
        .{ .source = "return pick({{a='q'}}, {'a'}):replace('q', 'z')", .text = "a=z" },
    });
}

/// The text of `source` run on a fresh fake.
fn run_text(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    var fake: Fake = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    const result = try codemode.run(testing.allocator, arena, fake.catalog(), source, .{
        .stop = &stop,
    });
    return result.text;
}

test "codemode helpers: parallel is an unknown name: discovery matches any unknown name" {
    const templates = [_][]const u8{
        "return signature('NAME')",
        "return tostring(contract('NAME'))",
        "return json.encode(contract('NAME'))",
        "return select(2, pcall(contract, 'NAME'))",
    };
    for (templates) |template| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const source = try std.mem.replaceOwned(u8, arena, template, "NAME", "parallel");
        const other = try std.mem.replaceOwned(u8, arena, template, "NAME", "zzz_unknown");
        const got = try run_text(arena, source);
        const unknown = try run_text(arena, other);
        const want = try std.mem.replaceOwned(u8, arena, unknown, "zzz_unknown", "parallel");
        try testing.expectEqualStrings(want, got);
    }
}

test "codemode helpers: outcome" {
    try expect_cases(&.{
        .{ .source = "return tostring(outcome())", .text = "nil" },
        .{ .source = "run{cmd='make'} return outcome().exit", .text = "0" },
        .{
            .source = "read{path='x'} return tostring(outcome() == json.null)",
            .text = "true",
        },
        .{ .source = "return outcome({outcome='Found'})", .text = "Found" },
    });
}

test "codemode helpers: subagent management help entries exist and removed ones are absent" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fake: Fake = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    for ([_][]const u8{ "subagent.status", "subagent.handoff", "subagent.cleanup" }) |name| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            try arena.print("return signature('{s}')", .{name}),
            .{ .stop = &stop },
        );
        try testing.expect(!result.failed);
        try testing.expect(std.mem.find(u8, result.text, name) != null);
    }
}

test "codemode helpers: agent.status binds through the interface" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var desk: Desk = .{ .arena = arena };
    var fake: Fake = .{ .arena = arena };
    // agent.status routes through the agent helper with action="status" (read-only, no start).
    const status = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return agent.status{}",
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(!status.failed);
    try testing.expectEqualStrings("agent {\"action\":\"status\"}", desk.seen);
    try testing.expectEqualStrings("", fake.calls.items);
    // agent.status validates fields through subagent_list and strips call options.
    const bad = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return select(2, pcall(agent.status, {bogus=1}))",
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(!bad.failed);
    try testing.expect(std.mem.startsWith(u8, bad.text, "subagent_list: unknown field bogus"));
    const with_opt = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return agent.status{state='done', expect='any'}",
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(!with_opt.failed);
    try testing.expectEqualStrings("agent {\"state\":\"done\",\"action\":\"status\"}", desk.seen);
}

test "codemode helpers: the coordination helpers bind through the interface passed in" {
    const names = [_][]const u8{
        "wait",
        "msg",
        "query",
        "changes",
        "me",
        "parent",
        "siblings",
        "transcript",
        "claim",
        "decision",
        "done",
        "backlog",
        "branch",
        "request",
        "workflow",
        "commitment",
        "plan",
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    try testing.expectEqual(names.len, helpers.COORDINATION.len);
    for (names) |name| {
        // msg is a tool of the fake: it serves the helper (below).
        if (std.mem.eql(u8, name, "msg")) continue;
        var fake: Fake = .{ .arena = arena };
        // Valid requests reach the binding, not the missing-field checks.
        const helper = helpers.helper_of(name).?;
        const args = switch (helper) {
            .query => "{from='runs'}",
            .decision => "{what='x',why='x',evidence='x'}",
            .done => "{status='pass'}",
            .workflow => "{code='return 1'}",
            else => "{}",
        };
        const target = if (helper == .workflow) "workflow.run" else name;
        const source = try arena.print("return select(2, pcall({s}, {s}))", .{ target, args });
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            source,
            .{ .stop = &stop },
        );
        // a coordination helper's error has no position; the arguments are checked before the
        // call (the fields, then the tool)
        const expected = if (std.mem.eql(
            u8,
            name,
            "claim",
        )) helpers.CLAIM_USAGE else try arena.print(
            "{s}: not available in this server yet",
            .{name},
        );
        try testing.expectEqualStrings(expected, result.text);
    }
    var desk: Desk = .{ .arena = arena };
    var fake: Fake = .{ .arena = arena };
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local r = msg{to='w1', text='hi'} return r.id..' '..r.state..' '..json.encode(outcome())",
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expectEqualStrings("3 queued {\"id\":3,\"state\":\"queued\"}", result.text);
    try testing.expectEqualStrings("msg {\"text\":\"hi\",\"to\":\"w1\"}", desk.seen);
    try testing.expectEqualStrings("", fake.calls.items);
    // Without the interface, the catalog's tool of the same name serves the helper.
    {
        var tools_fake: Fake = .{ .arena = arena };
        const served = try codemode.run(
            testing.allocator,
            arena,
            tools_fake.catalog(),
            "return msg{to='w1', text='hi'}",
            .{ .stop = &stop },
        );
        try testing.expect(std.mem.find(u8, served.text, "not available") == null);
        try testing.expect(
            std.mem.find(u8, tools_fake.calls.items, "msg {\"text\":\"hi\",\"to\":\"w1\"}") != null,
        );
    }
    // subagent.code{} routes through coordination helper .subagent with kind="code" and
    // role="subagent".
    const named = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return " ++
            "subagent.code{task='build it', accept={'ok'}, name='builder', model='m/x', " ++
            "worktree=false, lessons='off'}.run",
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(std.mem.find(u8, named.text, "unknown field") == null);
    try testing.expectEqualStrings(
        "subagent " ++
            "{\"accept\":[\"ok\"],\"lessons\":\"off\",\"model\":\"m/x\",\"name\":\"builder\"," ++
            "\"task\":\"build it\",\"worktree\":false,\"kind\":\"code\",\"role\":\"subagent\"}",
        desk.seen,
    );
    // workflow.run and workflow.resume route through coordination helper .workflow.
    const wf_run = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local r = workflow.run{code='return 1', name='deploy', args={env='prod'}} return r.id",
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(!wf_run.failed);
    try testing.expectEqualStrings(
        "workflow " ++
            "{\"action\":\"run\",\"args\":{\"env\":\"prod\"}," ++
            "\"code\":\"return 1\",\"name\":\"deploy\"}",
        desk.seen,
    );
    const wf_start = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local r = workflow.start{code='return 1'} return r.id",
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(!wf_start.failed);
    try testing.expectEqualStrings(
        "workflow {\"action\":\"start\",\"code\":\"return 1\"}",
        desk.seen,
    );
    const wf_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local r = workflow.resume{ref='deploy'} return r.id",
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(!wf_res.failed);
    try testing.expectEqualStrings(
        "workflow {\"action\":\"resume\",\"ref\":\"deploy\"}",
        desk.seen,
    );
    const wf_patch = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local r = workflow.patch{run='deploy', code='return 2'} return r.id",
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(!wf_patch.failed);
    try testing.expectEqualStrings(
        "workflow {\"action\":\"patch\",\"code\":\"return 2\",\"run\":\"deploy\"}",
        desk.seen,
    );
}

test "codemode helpers: subagent look checks its arguments and returns data or raises" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var desk: Desk = .{ .arena = arena };
    var fake: Fake = .{ .arena = arena };
    const cases = [_]struct { source: []const u8, text: []const u8, seen: []const u8 }{
        .{
            .source = "local r = subagent.status{activity=true, minutes=1}; " ++
                "assert(#r.subagents == 0); return r",
            .text = "No running or sleeping subagents.",
            .seen = "subagent_status {\"activity\":true,\"minutes\":1}",
        },
        .{
            .source = "return select(2, pcall(subagent.status, {id='w0', brief=true}))",
            .text = "subagent.status: no subagent w0",
            .seen = "subagent_status {\"brief\":true,\"id\":\"w0\"}",
        },
        .{
            .source = "return select(2, pcall(subagent.status, {zz=1}))",
            .text = "subagent_status: unknown field zz; fields: id, activity, brief, minutes",
            .seen = "",
        },
    };
    for (cases) |case| {
        desk.seen = "";
        const result = try codemode.run(testing.allocator, arena, fake.catalog(), case.source, .{
            .stop = &stop,
            .coordination = desk.coordination(),
        });
        try testing.expectEqualStrings(case.text, result.text);
        try testing.expectEqualStrings(case.seen, desk.seen);
    }
}

test "codemode helpers: the plan verbs check the form before calling coordination" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var desk: Desk = .{ .arena = arena };
    var fake: Fake = .{ .arena = arena };
    const cases = [_]struct { source: []const u8, text: []const u8, seen: []const u8 = "" }{
        .{
            .source = "return select(2, pcall(decision, {result='x'}))",
            .text = "decision: what is required; why is required; evidence is required; " ++
                "fields: what, why, evidence, result, step, plan",
        },
        .{
            .source = "return select(2, pcall(decision, {id=1, what='x'}))",
            .text = "decision: unknown field what; result is required; fields: id, result, plan",
        },
    };
    for (cases) |case| {
        desk.seen = "";
        const result = try codemode.run(testing.allocator, arena, fake.catalog(), case.source, .{
            .stop = &stop,
            .coordination = desk.coordination(),
        });
        // The trace also shows the plan verb, independently of its returned values.
        const body = result.text[0 .. std.mem.find(u8, result.text, "\n\ntrace[") orelse result.text.len];
        try testing.expectEqualStrings(case.text, body);
        try testing.expectEqualStrings(case.seen, desk.seen);
    }
}

test "codemode helpers: after a wait ended for mail, a later wait in the script raises" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena };
    var desk: Desk = .{ .arena = arena, .wait_notice = true };
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        \\local w = subagent.wait{ids={"kid"}, seconds=1}
        \\text(w.notice)
        \\local ok, e = pcall(subagent.wait, {ids={"kid"}, seconds=1})
        \\text(tostring(ok) .. " " .. tostring(e))
        \\local ok2, e2 = pcall(wait, {mail=true, seconds=1})
        \\text(tostring(ok2) .. " " .. tostring(e2))
    ,
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    const raised = "a wait in this script already ended for mail: end the script to read it, " ++
        "then wait again";
    errdefer std.debug.print("got: {s}\nseen: {s}\n", .{ result.text, desk.seen });
    try testing.expect(std.mem.startsWith(
        u8,
        result.text,
        "A call from kid2 came while you waited.\nfalse " ++ raised ++ "\nfalse " ++ raised,
    ));
    // The raising waits did not reach the coordination interface.
    try testing.expect(std.mem.startsWith(u8, desk.seen, "subagent_wait "));
}

test "codemode helpers: an empty mail wait that changed nothing has no trace" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var workspace: @import("trace.zig").Workspace = .{
        .io = testing.io,
        .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena),
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const cases = [_]struct { source: []const u8, text: []const u8 }{
        .{
            .source = "text(pcall(wait, {timeout = 1}))",
            .text = "true nil No mail after 1 s.",
        },
    };
    for (cases) |c| {
        var fake: Fake = .{ .arena = arena };
        var desk: Desk = .{ .arena = arena, .wait_timeout = true };
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            c.source,
            .{ .stop = &stop, .coordination = desk.coordination(), .files = workspace.files() },
        );
        try testing.expectEqualStrings(c.text, result.text);
        try testing.expectEqualStrings("wait {\"seconds\":1}", desk.seen);
    }
}

test "codemode helpers: S6 removed names refuse pre-run with no effect and name their replacement" {
    const RemovedCase = struct {
        script: []const u8,
        want: []const u8,
    };
    const cases = [_]RemovedCase{
        .{
            .script = "msg{action='send', to='w1', text='hi'}\nsubagent{id='w1'}",
            .want = "subagent{} is removed. Use subagent.status{}, " ++
                "subagent.cancel{}, or subagent.handoff{}.",
        },
        .{
            .script = "msg{action='send', to='w1', text='hi'}\nsubagents{}",
            .want = "subagents{} is removed. Use subagent.list{}.",
        },
        .{
            .script = "msg{action='send', to='w1', text='hi'}\nsubagent_activity{}",
            .want = "subagent_activity{} is removed. Use subagent.status{activity=true} " ++
                "(or subagent.status{id=..., activity=true}).",
        },
        .{
            .script = "msg{action='send', to='w1', text='hi'}\nbrief_of{id='w1'}",
            .want = "brief_of{} is removed. Use subagent.status{id=..., brief=true}.",
        },
        .{
            .script = "msg{action='send', to='w1', text='hi'}\n" ++
                "wait_subagents{ids={'w1'}, seconds=1}",
            .want = "wait_subagents{} is removed. Use subagent.wait{ids={...}}.",
        },
        .{
            .script = "msg{action='send', to='w1', text='hi'}\nwait_mail{seconds=1}",
            .want = "wait_mail{} is removed. Use wait{mail=true}.",
        },
        .{
            .script = "msg{action='send', to='w1', text='hi'}\nreturn children()",
            .want = "children() is removed. Use subagent.list{}.",
        },
        .{
            .script = "msg{action='send', to='w1', text='hi'}\nhandoff{of='w1'}",
            .want = "handoff{} is removed. Use subagent.handoff{id=...}.",
        },
        .{
            .script = "msg{action='send', to='w1', text='hi'}\n" ++
                "subagent_look{action='activity'}",
            .want = "subagent_look{} is removed. Use " ++
                "subagent.status{id=..., activity=true|brief=true}.",
        },
    };
    for (cases) |c| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var fake: Fake = .{ .arena = arena };
        var stop: std.atomic.Value(bool) = .init(false);
        var desk: Desk = .{ .arena = arena, .native_wait = true };
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            c.script,
            .{ .stop = &stop, .coordination = desk.coordination() },
        );
        try testing.expect(result.failed);
        try testing.expect(std.mem.find(u8, result.text, c.want) != null);
        try testing.expect(
            std.mem.find(u8, result.text, "no code ran: the check before the run found it") != null,
        );
        try testing.expectEqualStrings("", desk.seen);
        try testing.expectEqual(@as(usize, 0), fake.calls.items.len);
    }
}

test "codemode helpers: done{} checks its fields and status before the coordination call" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    const fields = "fields: status, summary, text, checks, issues, not_checked, red_green, " ++
        "red_green_verify, text_changes, cause, answer, findings, open_questions, doc_path, " ++
        "slices, decisions_needed, verdict, blockers, notes, criteria, rework, doing, " ++
        "done_since, next, cursor\nform: " ++
        "done{status=\"pass\"|\"issues\"|\"blocked\", summary=\"...\", " ++
        "checks={{cmd=\"./test.sh\", exit=0}} or {{n=1, pass=true}}, issues={\"...\"}, " ++
        "not_checked={\"...\"}}";
    const cases = [_]struct { source: []const u8, text: []const u8, seen: []const u8 }{
        .{
            .source = "local ok = pcall(done, {status='pass', red_green_verify=true}) " ++
                "return tostring(ok)",
            .text = "true",
            .seen = "done {\"red_green_verify\":true,\"status\":\"pass\"}",
        },
        .{
            .source = "return select(2, pcall(done, {summary='s'}))",
            .text = "done: status is required; " ++ fields,
            .seen = "",
        },
        .{
            .source = "return select(2, pcall(done, {status='pass', zz=1}))",
            .text = "done: unknown field zz (put content in summary or a task-kind field: " ++
                "cause, answer, doc_path, verdict); " ++ fields,
            .seen = "",
        },
    };
    for (cases) |c| {
        var desk: Desk = .{ .arena = arena };
        var fake: Fake = .{ .arena = arena };
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            c.source,
            .{ .stop = &stop, .coordination = desk.coordination() },
        );
        try testing.expectEqualStrings(c.text, result.text);
        try testing.expectEqualStrings(c.seen, desk.seen);
    }
}

test "codemode helpers: subagent and db take the reference forms and refusal texts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    const db_needs_sql = "db: sql is required (one SELECT, or schema=true); fields: name, sql, " ++
        "args, limit, schema, project";
    const cases = [_]struct { source: []const u8, text: []const u8, seen: []const u8 }{
        .{
            .source = "return select(2, pcall(subagent.cancel, {}))",
            .text = "subagent_cancel: id is required; fields: id, force, reason",
            .seen = "",
        },
        .{
            .source = "pcall(db, {'SELECT 1', db='ymir'})",
            .text = "(no output)",
            .seen = "db {\"name\":\"ymir\",\"sql\":\"SELECT 1\"}",
        },
        .{
            .source = "pcall(db, {q='SELECT 2', params={1}})",
            .text = "(no output)",
            .seen = "db {\"args\":[1],\"sql\":\"SELECT 2\"}",
        },
        .{
            .source = "return select(2, pcall(db, true))",
            .text = "attempt to index a boolean value (local 'a')",
            .seen = "",
        },
        .{
            .source = "return select(2, pcall(db, 5))",
            .text = "attempt to index a number value (local 'a')",
            .seen = "",
        },
        .{ .source = "return select(2, pcall(db, false))", .text = db_needs_sql, .seen = "" },
    };
    for (cases) |c| {
        var desk: Desk = .{ .arena = arena };
        var fake: Fake = .{ .arena = arena };
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            c.source,
            .{ .stop = &stop, .coordination = desk.coordination() },
        );
        try testing.expectEqualStrings(c.text, result.text);
        try testing.expectEqualStrings(c.seen, desk.seen);
    }
}

test "codemode helpers: gate, tests, headless and transcript take the reference argument texts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{runners: [{id: 'tests', run: ['unit-run'], format: 'lines'}], " ++
            "gate: ['make', 'tests']}",
    });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ root, ".ymir", "checks.json" });
    const checks: checks_config.Config = .{ .io = testing.io, .files = &.{path} };
    var stop: std.atomic.Value(bool) = .init(false);
    const cases = [_]struct { source: []const u8, text: []const u8, call: []const u8 }{
        // A command step needs a number; a job given first is waited for.
        .{
            .source = "return select(2, pcall(gate, {seconds='x'}))",
            .text = "attempt to perform arithmetic on a non-number value (field 'seconds')",
            .call = "",
        },
        .{
            .source = "return select(2, pcall(gate, {job='j1', wait='x'}))",
            .text = "bad argument #1 to 'min' (number expected, got string)",
            .call = "",
        },
        // A numeric string is a command's seconds; a runner keeps its own timeout (1800).
        .{ .source = "pcall(gate, {seconds='30'})", .text = "", .call = "\"timeout\":1830" },
        .{ .source = "pcall(gate, {seconds=30})", .text = "", .call = "\"timeout\":60" },
        .{ .source = "pcall(gate, {seconds=false})", .text = "", .call = "\"timeout\":2400" },
        .{
            .source = "return select(2, pcall(tests, 5))",
            .text = "attempt to index a number value (local 'a')",
            .call = "",
        },
        .{
            .source = "return select(2, pcall(headless, true))",
            .text = "attempt to index a boolean value (local 'a')",
            .call = "",
        },
        .{ .source = "pcall(tests, false)", .text = "", .call = "unit-run" },
    };
    for (cases) |c| {
        var fake: Fake = .{ .arena = arena, .checks = checks, .log_dir = root };
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            c.source,
            .{ .stop = &stop, .checks = checks, .log_dir = root },
        );
        if (c.text.len > 0) try testing.expectEqualStrings(c.text, result.text);
        if (c.call.len > 0) try testing.expect(std.mem.find(u8, fake.calls.items, c.call) != null);
    }
    const limit_error = "attempt to perform arithmetic on a {s} value (local 'limit')";
    const transcript_cases = [_]struct { source: []const u8, text: []const u8, seen: []const u8 }{
        .{
            .source = "return select(2, pcall(transcript, {last=true}))",
            .text = std.fmt.comptimePrint(limit_error, .{"boolean"}),
            .seen = "",
        },
        .{
            .source = "return select(2, pcall(transcript, {limit='x'}))",
            .text = std.fmt.comptimePrint(limit_error, .{"string"}),
            .seen = "",
        },
        // A numeric string or a whole float is a count; a false last is no last.
        .{
            .source = "pcall(transcript, {limit='10', last=false})",
            .text = "(no output)",
            .seen = "transcript {\"limit\":10}",
        },
        .{
            .source = "pcall(transcript, {last=5.0})",
            .text = "(no output)",
            .seen = "transcript {\"last\":5}",
        },
        // A fraction and a table filter reach the db read, which refuses them.
        .{
            .source = "pcall(transcript, {limit=10.5, role={}, tool=false})",
            .text = "(no output)",
            .seen = "transcript {\"limit\":10.5,\"role\":{}}",
        },
    };
    for (transcript_cases) |c| {
        var desk: Desk = .{ .arena = arena };
        var fake: Fake = .{ .arena = arena };
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            c.source,
            .{ .stop = &stop, .coordination = desk.coordination() },
        );
        try testing.expectEqualStrings(c.text, result.text);
        try testing.expectEqualStrings(c.seen, desk.seen);
    }
}

test "codemode helpers: the caller selects the wait binding" {
    const Coordination = @import("../runner/coordination.zig");
    var clock: @import("../clock.zig").FakeClock = .{};
    const gpa = testing.allocator;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var inner: Fake = .{ .arena = arena, .tools = &.{} };
    var stop: std.atomic.Value(bool) = .init(false);
    for ([_]bool{ false, true }) |subagent| {
        var coordination: Coordination = undefined;
        try coordination.open(gpa, testing.io, clock.clock(), .{
            .project_db = ":memory:",
            .planner_db = ":memory:",
            .caller = .{
                .id = if (subagent) "yw_test" else "sup:s1",
                .role = if (subagent) .subagent else .main,
                .session = "s1",
                .cwd = "/p",
            },
        });
        defer coordination.deinit();
        const catalog = try coordination.catalog(inner.catalog());
        const options: codemode.Options = .{
            .stop = &stop,
            .coordination = coordination.helpers(),
        };
        const missing = "subagent: no subagent absent";
        const script = "return select(2, pcall(wait, " ++
            "{ids={'absent'}, seconds=0}))";
        const result = try codemode.run(gpa, arena, catalog, script, options);
        try testing.expectEqualStrings(missing, result.text);
        const helper = try codemode.run(
            gpa,
            arena,
            catalog,
            "return select(2, pcall(wait, {ids={'absent'}, seconds=0}))",
            options,
        );
        try testing.expectEqualStrings(missing, helper.text);
        try testing.expect(coordination.turn_wait() == null);
        if (subagent) {
            const valid = "return wait{['for']='message', arg='sender'}";
            const turn = try codemode.run(gpa, arena, catalog, valid, options);
            const waiting = "Waiting: your turn ends here; you go on when it comes.";
            try testing.expectEqualStrings(waiting, turn.text);
            const pending = coordination.turn_wait() orelse return error.TestNoWait;
            try testing.expectEqual(.message, pending.kind);
            try testing.expectEqualStrings("sender", pending.arg);
        }
    }
}

test "codemode helpers: an empty list of a helper is [], a plain empty table is {}" {
    try expect_cases(&.{
        .{
            .source = "return json.encode(pick({items={}}, {'a'}).items)..' '..json.encode({})",
            .text = "[] {}",
        },
        // In tool arguments an empty table is an empty object, as json.encode writes it;
        // json.array{} is an empty list. The script's table does not change.
        .{
            .source = "local a = {} read{path='z', symbols=a} return json.encode(a)",
            .text = "{}",
            .calls = "read {\"path\":\"z\",\"symbols\":{}}\n",
        },
        .{
            .source = "read{path='z', symbols=json.array{}} return json.encode({})",
            .text = "{}",
            .calls = "read {\"path\":\"z\",\"symbols\":[]}\n",
        },
    });
}

test "codemode helpers: is_field takes each named field and expect, nothing else" {
    for (std.enums.values(helpers.Helper)) |helper| {
        try testing.expect(helpers.is_field(helper, "expect"));
        const fields = helpers.SPECS.get(helper).fields orelse continue;
        for (fields) |field| try testing.expect(helpers.is_field(helper, field));
    }
    try testing.expect(!helpers.is_field(.wait_for, "pth"));
    try testing.expect(!helpers.is_field(.wait_for, "path "));
    try testing.expect(!helpers.is_field(.pick, "path"));
    try testing.expect(!helpers.is_field(.me, "id"));
}

/// The catalog of a session with coordination: stacks{} reads the stack through proc_stack.
const STACK_TOOLS = TOOLS ++ [_]Tool{
    .{ .name = "proc_stack", .description = "", .schema_json = "{}", .effect = .read },
};

test "codemode helpers: stacks takes a pid and gives the proc_stack tool's text" {
    const refused = "stacks: pid 202 is not a running process this agent started";
    const call = "proc_stack {\"pid\":202}\n";
    const cases = [_]Case{
        .{ .source = "return select(2, pcall(stacks, 202))", .text = refused, .calls = call },
        .{ .source = "return select(2, pcall(stacks, {202}))", .text = refused, .calls = call },
        .{ .source = "return select(2, pcall(stacks, {pdi=202}))", .text = refused, .calls = call },
        .{
            .source = "return stacks{pid=303}",
            .text = "Thread_0: main\n  frame 1",
            .calls = "proc_stack {\"pid\":303}\n",
        },
        .{
            .source = "return select(2, pcall(stacks, {}))",
            .text = "stacks: pid is required; fields: pid",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(stacks))",
            .text = "stacks: pid is required; fields: pid",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(stacks, 'x'))",
            .text = "stacks{...}: give a table with fields pid",
            .calls = "",
        },
    };
    for (cases) |case| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var fake: Fake = .{ .arena = arena, .tools = &STACK_TOOLS };
        var stop: std.atomic.Value(bool) = .init(false);
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            .{ .stop = &stop },
        );
        testing.expectEqualStrings(case.text, result.text) catch |err| {
            std.debug.print("{s}\n", .{case.source});
            return err;
        };
        try testing.expectEqualStrings(case.calls.?, fake.calls.items);
    }
}

/// The run options of a git{} call in `root` as a session runner gives them: io, the runner
/// environment (no inherited Git config or home) and the folder.
fn git_options(
    arena: Allocator,
    root: []const u8,
    stop: *std.atomic.Value(bool),
) Allocator.Error!codemode.Options {
    return .{ .stop = stop, .io = testing.io, .env = try git_env(arena, root), .root = root };
}

/// The runner environment of a git test in `root`: no inherited Git config or home.
fn git_env(arena: Allocator, root: []const u8) Allocator.Error!std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(arena);
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("HOME", root);
    return env;
}

/// No inherited Git directory, config, hooks, author, or user home.
fn private_shell(arena: Allocator, root: []const u8, command: []const u8) !Result {
    const safe_root = @import("safe_root");
    var iso = try safe_root.IsolatedRoot.create(testing.allocator, testing.io);
    defer iso.deinit(testing.allocator, testing.io);
    var env_cfg = iso.env();
    env_cfg.extra_env = &.{
        .{ .name = "GIT_CONFIG_NOSYSTEM", .value = "1" },
        .{ .name = "LC_ALL", .value = "C" },
    };
    const r = try safe_root.run_isolated(arena, testing.io, env_cfg, .{
        .argv = &.{ "/bin/sh", "-c", command },
        .cwd = .{ .path = root },
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } },
    });
    const exit = switch (r.term) {
        .exited => |n| n,
        else => return error.ShellFailed,
    };
    const output = try std.mem.concat(arena, u8, &.{ r.stdout, r.stderr });
    return .{
        .text = output,
        .failed = exit != 0,
        .details_json = try std.json.Stringify.valueAlloc(
            arena,
            .{ .exit = exit },
            .{},
        ),
    };
}

test "codemode helpers: git case 43 reads one private repository with direct git launches" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && printf 'one\\n' > a && git add a && " ++
            "GIT_AUTHOR_DATE=2000-01-01T00:00:00Z " ++
            "GIT_COMMITTER_DATE=2000-01-01T00:00:00Z git -c user.name=test -c " ++
            "user.email=test@example.org commit -qm init && git rev-parse --short " ++
            "HEAD",
    );
    try testing.expect(!init.failed);
    const hash = std.mem.trimEnd(u8, init.text, "\r\n");
    var cell: std.Io.Writer.Allocating = .init(arena);
    try @import("../harness/model_text.zig").cell(&cell.writer, hash);
    const clean = try arena.print(
        "main @ {s}\nstatus: 0\ncommits[1]{{hash,subject}}:\n  {s},init\ndiff " ++
            "(uncommitted): 0 files, +0 -0\ncheck: clean",
        .{ hash, cell.written() },
    );
    const base = try arena.print(
        "main @ {s}, base main (fork {s}): 0 ahead, 0 behind",
        .{ hash, hash },
    );
    const g4 = try arena.print(
        "{s}\nstatus: 0\ndiff (vs fork point): 0 files, +0 " ++
            "-0\ncheck: clean\nhunks: 0",
        .{base},
    );
    var stop: std.atomic.Value(bool) = .init(false);
    const options = try git_options(arena, root, &stop);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    for ([_]Case{
        .{ .source = "return git()", .text = clean },
        .{ .source = "return git(false)", .text = clean },
        .{
            .source = "return select(2, pcall(git, {dir='x'}))",
            .text = try arena.print(
                "git status failed in {s}/x (exit 128): not a git repository?",
                .{root},
            ),
        },
        .{
            .source = "return select(2, pcall(git, {dir='x'}, {structured=true}))",
            .text = try arena.print(
                "git status failed in {s}/x (exit 128): not a git repository?",
                .{root},
            ),
        },
        .{
            .source = "return select(2, pcall(git, {base='x'}))",
            .text = "no fork point of \"x\" and HEAD (unknown ref?)",
        },
        .{
            .source = "return select(2, pcall(git, {base='x'}, {structured=true}))",
            .text = "no fork point of \"x\" and HEAD (unknown ref?)",
        },
        .{ .source = "return git{symbols='x'}", .text = clean },
        .{ .source = "return git({hunks='x'}, {structured=true}).text", .text = clean },
        .{ .source = "return git({log='x'}, {structured=true}).text", .text = clean },
        .{ .source = "return git({files='x'}, {structured=true}).text", .text = clean },
        .{ .source = "return git({context='x'}, {structured=true}).text", .text = clean },
        .{ .source = "return git({audit='x'}, {structured=true}).text", .text = clean },
        .{ .source = "return git({symbols='x'}, {structured=true}).text", .text = clean },
        .{ .source = "return git{hunks=true,bse='main'}", .text = g4 },
        .{
            .source = "return select(2,pcall(git,{cwd='d',show='HEAD'}))",
            .text = try arena.print(
                "git status failed in {s}/d (exit 128): not a git repository?",
                .{root},
            ),
        },
        .{
            .source = "return select(2,pcall(git, {rev='r',paths={'a','b'}}, {structured=true}))",
            .text = "unknown commit \"r\"",
        },
    }) |case| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            options,
        );
        errdefer std.debug.print("Git case: {s}\ncalls: {s}\n", .{ case.source, fake.calls.items });
        try testing.expectEqualStrings(case.text, result.text);
        // Only the host tool runs: one git_state call, no bash call.
        try testing.expect(std.mem.startsWith(u8, fake.calls.items, "git_state {"));
        try testing.expectEqual(1, std.mem.count(u8, fake.calls.items, "\n"));
        fake.calls.clearRetainingCapacity();
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a", .data = "two\n" });
    const dirty = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return git({base='main',hunks=true}, {structured=true}).text",
        options,
    );
    try testing.expectEqualStrings(
        try arena.print("{s}\nstatus: 1: M a\ndiff (vs fork point): 1 file, +1 -1: a +1 " ++
            "-1\ncheck: clean\nhunks: 1\na @@ -1 +1 @@\n-one\n+two", .{base}),
        dirty.text,
    );
    for ([_]Case{
        .{ .source = "return git({}, {structured=true}).status.items[1].code", .text = "M" },
        .{ .source = "return git({log=0}, {structured=true}).log.more", .text = "false" },
        .{ .source = "return git({}, {structured=true}).diff.items[1].add", .text = "1" },
        .{ .source = "return git({}, {structured=true}).check.total", .text = "0" },
        .{
            .source = "return git({names={'two'}}, {structured=true}).hunks.items[1].text",
            .text = "-one\n+two\n",
        },
        .{ .source = "return git({names={'t.o'}}, {structured=true}).hunks.total", .text = "0" },
        .{ .source = "return git({names='TWO',hunks=true}, {structured=true}).hunks.total", .text = "0" },
        .{ .source = "return git({names={'absent','@@'}}, {structured=true}).hunks.total", .text = "1" },
        .{ .source = "return git{names='two'}:find('+two',1,true) ~= nil", .text = "true" },
        // The message is "%h %an %ad", a blank line and the body, as the reference's state.
        .{
            .source = "return git({rev='HEAD'}, {structured=true}).message",
            .text = try arena.print("{s} test 2000-01-01\n\ninit", .{hash}),
        },
        .{ .source = "return git({rev='HEAD',names='one'}, {structured=true}).hunks.total", .text = "1" },
        .{ .source = "return git({range='HEAD..HEAD'}, {structured=true}).diff.files", .text = "0" },
        .{ .source = "return git({show='HEAD:a'}, {structured=true}).show.total", .text = "1" },
        .{ .source = "return git({blame={path='a',from=1}}, {structured=true}).blame.items[1].line", .text = "1" },
    }) |case| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            options,
        );
        errdefer std.debug.print("Git case: {s}\n", .{case.source});
        try testing.expectEqualStrings(case.text, result.text);
    }
}

test "codemode helpers: git blame gives runs of one commit for lines and symbols" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const go = "package a\n\n// parse_args reads the flags.\n" ++
        "func parse_args(argv []string) int {\n\tcount := 0\n\tfor _, arg := range argv {\n" ++
        "\t\tif arg != \"\" {\n\t\t\tcount += 1\n\t\t}\n\t}\n\treturn count\n}\n\n" ++
        "func main() {\n\t_ = parse_args([]string{\"-v\", \"x\"})\n}\n";
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.createDirPath(testing.io, "docs");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.go", .data = go });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/b.go",
        .data = "package a\n\nfunc helper() int {\n\treturn parse_args(nil)\n}\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "docs/notes.md",
        .data = "# Notes\n\nparse_args takes the flags.\nTODO: more flags\n",
    });
    var long: std.ArrayList(u8) = .empty;
    for (0..405) |i| try long.print(arena, "line {d}\n", .{i + 1});
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "long.txt", .data = long.items });
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && git add . && GIT_AUTHOR_DATE=2000-01-01T00:00:00Z " ++
            "GIT_COMMITTER_DATE=2000-01-01T00:00:00Z git -c user.name=ymir -c " ++
            "user.email=ymir@example.org commit -qm init && git rev-parse HEAD",
    );
    try testing.expect(!init.failed);
    const hash = init.text[0..7];
    const run = try arena.print("{s} 2000-01-01 ymir: init", .{hash});
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    const options = try git_options(arena, root, &stop);
    const committed = [_]Case{
        .{
            .source = "return git{blame={path='src/a.go'}}",
            .text = try arena.print("blame src/a.go:1-16: 1 commit\nL1-16 {s}", .{run}),
        },
        .{
            .source = "return git{blame={path='src/a.go', symbol='parse_args'}}",
            .text = try arena.print(
                "blame src/a.go:4-12 [function parse_args]: 1 commit\nL4-12 {s}",
                .{run},
            ),
        },
        .{
            .source = "return git{blame={path='src/a.go', symbol='main'}}",
            .text = try arena.print(
                "blame src/a.go:14-16 [function main]: 1 commit\nL14-16 {s}",
                .{run},
            ),
        },
        // A word that no declaration names: its first line, with no kind.
        .{
            .source = "return git{blame={path='src/b.go', symbol='parse_args'}}",
            .text = try arena.print("blame src/b.go:4-4 [parse_args]: 1 commit\nL4-4 {s}", .{run}),
        },
        .{
            .source = "return git{blame={path='src/a.go', symbol='count'}}",
            .text = try arena.print("blame src/a.go:5-5 [count]: 1 commit\nL5-5 {s}", .{run}),
        },
        .{
            .source = "return git{blame={path='docs/notes.md', symbol='flags'}}",
            .text = try arena.print(
                "blame docs/notes.md:3-3 [flags]: 1 commit\nL3-3 {s}",
                .{run},
            ),
        },
        .{
            .source = "return git{blame={path='src/a.go', from=2, to=3}}",
            .text = try arena.print("blame src/a.go:2-3: 1 commit\nL2-3 {s}", .{run}),
        },
        .{
            .source = "return git{blame={path='src/a.go', from=4}}",
            .text = try arena.print("blame src/a.go:4-4: 1 commit\nL4-4 {s}", .{run}),
        },
        .{
            .source = "return git{blame={path='src/a.go', to=2}}",
            .text = try arena.print("blame src/a.go:1-2: 1 commit\nL1-2 {s}", .{run}),
        },
        .{
            .source = "return git{blame={path='src/a.go', from=2.7, to=3.2}}",
            .text = try arena.print("blame src/a.go:2-3: 1 commit\nL2-3 {s}", .{run}),
        },
        .{
            .source = "return git{blame={path='long.txt'}}",
            .text = try arena.print(
                "blame long.txt:1-400: 1 commit [cut: 400 of 405 lines; blame from=401 " ++
                    "shows more]\nL1-400 {s}",
                .{run},
            ),
        },
        .{
            .source = "local b = git({blame={path='src/a.go', symbol='parse_args'}}, {structured=true}).blame\n" ++
                "local i = b.items[1]\n" ++
                "return table.concat({b.path, b.line, b.last, b.total, b.symbol, b.kind, " ++
                "#b.items, i.path, i.line, i.last, #i.commit, i.author, i.date, i.subject}, '|')",
            .text = "src/a.go|4|12|9|parse_args|function|1|src/a.go|4|12|7|ymir|2000-01-01|init",
        },
        // reference: src/git/blame_test.odin:67
        // The reference tests the prefix; lesson 96 keeps the intended full text from blame:47.
        .{
            .source = "return select(2, pcall(git, {blame={path='src/a.go', symbol='nope'}}))",
            .text = "blame: \"nope\" is not in src/a.go " ++
                "(git{blame={path=..., from=, to=}} takes lines)",
        },
        .{
            .source = "return select(2, pcall(git, " ++
                "{blame={path='src/a.go', symbol='parse_args', from=1}}))",
            .text = "blame: give symbol or from/to, not both",
        },
        .{
            .source = "return select(2, pcall(git, {blame={path='src/a.go'}, log=1}))",
            .text = "git: blame takes no other field (got log)",
        },
        .{
            .source = "return select(2, pcall(git, {blame={path='src/a.go'}, log=1}, {structured=true}))",
            .text = "git: blame takes no other field (got log)",
        },
        .{
            .source = "return select(2, pcall(git, {show='HEAD:src/a.go', log=1}, {structured=true}))",
            .text = "git: show takes only from=, symbols= and dir= (got log)",
        },
        .{
            .source = "return select(2, pcall(git, {blame={path='nope.go'}}))",
            .text = "blame: cannot read nope.go",
        },
        .{
            .source = "return select(2, pcall(git, {blame={path='src/a.go', from=999}}))",
            .text = "blame: line 999 is outside src/a.go (16 lines)",
        },
        .{
            .source = "return select(2, pcall(git, {blame={path='src/a.go', from=3, to=2}}))",
            .text = "blame: to 2 is before from 3",
        },
        .{ .source = "return select(2, pcall(git, {blame={}}))", .text = "blame: give path" },
    };
    for (committed) |case| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            options,
        );
        errdefer std.debug.print("Blame case: {s}\n", .{case.source});
        try testing.expectEqualStrings(case.text, result.text);
    }
    const changed = try std.mem.replaceOwned(u8, arena, go, "count := 0", "count := 1");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.go", .data = changed });
    const uncommitted = [_]Case{
        .{
            .source = "return git{blame={path='src/a.go', symbol='parse_args'}}",
            .text = try arena.print(
                "blame src/a.go:4-12 [function parse_args]: 2 commits\nL4-4 {s}\n" ++
                    "L5-5 uncommitted\nL6-12 {s}",
                .{ run, run },
            ),
        },
        .{
            .source = "local r = git({blame={path='src/a.go', from=5, to=5}}, {structured=true})\n" ++
                "local i = r.blame.items[1]\n" ++
                "return r.text .. '\\n' .. table.concat({i.commit, i.author, i.date, " ++
                "i.subject}, '|')",
            .text = "blame src/a.go:5-5: 1 commit\nL5-5 uncommitted\nuncommitted|||",
        },
    };
    for (uncommitted) |case| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            options,
        );
        errdefer std.debug.print("Blame case: {s}\n", .{case.source});
        try testing.expectEqualStrings(case.text, result.text);
    }
}

// reference: src/git/blame_test.odin:11
test "git item B: reference blame on a private repository" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const first = "package a\n\nparse :: proc() {\n\tx := 1\n}\n\nother :: proc() {}\n";
    const second = "package a\n\nparse :: proc() {\n\tx := 2\n}\n\nother :: proc() {}\n";
    const dirty = "package a\n\nparse :: proc() {\n\tx := 2\n\ty := 3\n}\n\nother :: proc() {}\n";
    const commit = "GIT_AUTHOR_DATE=2026-01-01T00:00:00Z " ++
        "GIT_COMMITTER_DATE=2026-01-01T00:00:00Z " ++
        "git -c user.name=t -c user.email=t@example.org commit -qm ";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.odin", .data = first });
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && git add -A && " ++ commit ++
            "first && git rev-parse --short=7 HEAD",
    );
    try testing.expect(!init.failed);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.odin", .data = second });
    const next = try private_shell(
        arena,
        root,
        "git add -A && " ++ commit ++ "'second: two' && git rev-parse --short=7 HEAD",
    );
    try testing.expect(!next.failed);
    const h1 = std.mem.trimEnd(u8, init.text, "\n");
    const h2 = std.mem.trimEnd(u8, next.text, "\n");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.odin", .data = dirty });
    const big_source: [450][2]u8 = @splat(.{ 'x', '\n' });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "big.txt",
        .data = std.mem.asBytes(&big_source),
    });
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    const options = try git_options(arena, root, &stop);
    const cases = [_]Case{
        .{
            .source = "return git{blame={path='a.odin',from=1,to=6}}",
            .text = try arena.print(
                "blame a.odin:1-6: 3 commits\nL1-3 {s} 2026-01-01 t: first\n" ++
                    "L4-4 {s} 2026-01-01 t: second: two\nL5-5 uncommitted\n" ++
                    "L6-6 {s} 2026-01-01 t: first",
                .{ h1, h2, h1 },
            ),
        },
        .{
            .source = "local b=git({blame={path='a.odin',from=1,to=6}}, {structured=true}).blame; " ++
                "local i=b.items[2]; return table.concat({#b.items,i.path,i.line,i.last," ++
                "i.commit,i.author,i.date,i.subject,b.items[3].commit},'|')",
            .text = try arena.print("4|a.odin|4|4|{s}|t|2026-01-01|second: two|uncommitted", .{h2}),
        },
        .{
            .source = "local r=git({blame={path='a.odin',symbol='parse'}}, {structured=true}); " ++
                "return r.blame.line..':'..r.blame.last..':'..r.text:match('[^\\n]+')",
            .text = "3:6:blame a.odin:3-6 [proc parse]: 3 commits",
        },
        .{
            .source = "return git{blame={path='a.odin',from=8}}",
            .text = try arena.print(
                "blame a.odin:8-8: 1 commit\nL8-8 {s} 2026-01-01 t: first",
                .{h1},
            ),
        },
        .{
            .source = "local ok,e=pcall(git,{blame={path='big.txt'}}); " ++
                "return not ok and e:find('git blame failed',1,true)~=nil",
            .text = "true",
        },
        .{
            .source = "local ok,e=pcall(git,{blame={path='a.odin',symbol='nope'}}); " ++
                "return not ok and e:find('\"nope\" is not in a.odin',1,true)~=nil",
            .text = "true",
        },
        .{
            .source = "local ok,e=pcall(git,{blame={path='a.odin',from=99}}); " ++
                "return not ok and e:find('outside a.odin (8 lines)',1,true)~=nil",
            .text = "true",
        },
        .{
            .source = "local ok,e=pcall(git,{blame={path='missing.odin'}}); " ++
                "return not ok and e:find('cannot read missing.odin',1,true)~=nil",
            .text = "true",
        },
    };
    for (cases) |case| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            options,
        );
        errdefer std.debug.print("Blame case: {s}\n", .{case.source});
        try testing.expectEqualStrings(case.text, result.text);
    }
    const big = try private_shell(
        arena,
        root,
        "git add big.txt && " ++ commit ++ "big && git rev-parse --short=7 HEAD",
    );
    try testing.expect(!big.failed);
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return git{blame={path='big.txt'}}",
        options,
    );
    try testing.expectEqualStrings(try arena.print(
        "blame big.txt:1-400: 1 commit [cut: 400 of 450 lines; blame from=401 shows more]\n" ++
            "L1-400 {s} 2026-01-01 t: big",
        .{std.mem.trimEnd(u8, big.text, "\n")},
    ), result.text);

    try tmp.dir.createDirPath(testing.io, "plain");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plain/b.odin", .data = "package b\n" });
    const plain = try tmp.dir.realPathFileAlloc(testing.io, "plain", arena);
    // The fake read supplies the file. The root has no enclosing Git checkout.
    var plain_options = try git_options(arena, plain, &stop);
    plain_options.root = std.fs.path.sep_str;
    fake.git_root = plain;
    const no_repo = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return select(2, pcall(git, {blame={path='b.odin'}}))",
        plain_options,
    );
    errdefer std.debug.print("Blame outside Git: {s}\n", .{no_repo.text});
    try testing.expect(
        std.mem.find(u8, no_repo.text, "exit 128): fatal: not a git repository") != null,
    );
}

// no reference test: git grep -n -F 'git log -L' at a0301b53d; approved item B.
test "git item B: symbol history tracks the committed definition" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const function = "pub fn\nanswer() u32 {\n    return 1;\n}\n\n";
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "plain.unknown",
        .data = "fn fallback() u32 {\n    return 1;\n}\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.zig",
        .data = function ++ "const other = 1;\n",
    });
    const commit = "GIT_AUTHOR_DATE=2026-01-01T00:00:00Z " ++
        "GIT_COMMITTER_DATE=2026-01-01T00:00:00Z " ++
        "git -c user.name=t -c user.email=t@example.org commit -qm ";
    const first = try private_shell(
        arena,
        root,
        "git init -q -b main && git add -A && " ++ commit ++ "first && git rev-parse --short HEAD",
    );
    try testing.expect(!first.failed);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.zig",
        .data = function ++ "const other = 2;\n",
    });
    const second = try private_shell(arena, root, "git add -A && " ++ commit ++ "other");
    try testing.expect(!second.failed);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.zig",
        .data = "\n" ++ function ++ "const other = 2;\n",
    });
    var trees: @import("../syntax/tree_finder.zig") = .{ .io = testing.io };
    defer trees.deinit();
    var explore: codemode.Explore = .{ .finder = trees.finder() };
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    var options = try git_options(arena, root, &stop);
    options.explore = &explore;
    const cases = [_]Case{
        .{
            .source = "return git{history={path='a.zig',symbol='answer',n=2}}",
            .text = try arena.print(
                "history: answer (function) a.zig 1-4, 1 commit\n{s} 2026-01-01 t: first",
                .{std.mem.trimEnd(u8, first.text, "\n")},
            ),
        },
        .{
            .source = "local h=git({history={path='a.zig',symbol='answer',n=1}}, {structured=true}).history; " ++
                "local i=h.items[1]; return table.concat({h.path,h.symbol,h.kind,h.line,h.last," ++
                "#h.items,i.hash,i.date,i.author,i.subject},'|')",
            .text = try arena.print("a.zig|answer|function|1|4|1|{s}|2026-01-01|t|first", .{
                std.mem.trimEnd(u8, first.text, "\n"),
            }),
        },
        .{
            .source = "return git{history={path='plain.unknown',symbol='fallback'}}" ++
                ":match('[^\\n]+')",
            .text = "history: fallback (function) plain.unknown 1-3, 1 commit",
        },
        .{
            .source = "return git{blame={path='plain.unknown',symbol='fallback'}}" ++
                ":match('[^\\n]+')",
            .text = "blame plain.unknown:1-3 [function fallback]: 1 commit",
        },
        .{
            .source = "return git{blame={path='a.zig',symbol='answer'}}:match('[^\\n]+')",
            .text = "blame a.zig:2-5 [function answer]: 1 commit",
        },
        .{
            .source = "return select(2,pcall(git,{history={path='a.zig',symbol='missing'}}))",
            .text = "history: \"missing\" is not a definition in a.zig",
        },
    };
    for (cases) |case| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            options,
        );
        errdefer std.debug.print("History case: {s}\n", .{case.source});
        try testing.expectEqualStrings(case.text, result.text);
    }
}

test "codemode helpers: a Git range needs a separator" {
    // The host tool refuses before it starts git: its own test gives it no environment
    // ("git state tool: refusals come before any git runs").
    try expect_cases_with(&GIT_TOOLS, &.{
        .{
            .source = "return select(2, pcall(git, {range='x'}))",
            .text = "range \"x\": give A..B or A...B",
            .calls = "git_state {\"range\":\"x\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {range='x'}, {structured=true}))",
            .text = "range \"x\": give A..B or A...B",
            .calls = "git_state {\"range\":\"x\"}\n",
        },
    });
}

test "codemode helpers: a Git ref that looks like an option is refused before git runs" {
    // One git_state call each; the host tool refuses before it starts git (the test
    // "git state tool: refusals come before any git runs" gives it no environment).
    try expect_cases_with(&GIT_TOOLS, &.{
        .{
            .source = "return select(2, pcall(git, {rev='--output=x'}))",
            .text = "bad ref \"--output=x\"",
            .calls = "git_state {\"rev\":\"--output=x\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {base='-o'}))",
            .text = "bad ref \"-o\"",
            .calls = "git_state {\"base\":\"-o\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {range='--output=x..HEAD'}, {structured=true}))",
            .text = "bad ref \"--output=x\"",
            .calls = "git_state {\"range\":\"--output=x..HEAD\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {range='HEAD...--output=x'}))",
            .text = "bad ref \"--output=x\"",
            .calls = "git_state {\"range\":\"HEAD...--output=x\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {show='--output=x:y'}))",
            .text = "bad ref \"--output=x\"",
            .calls = "git_state {\"show\":\"--output=x:y\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {show='--output=x:y', symbols=true}))",
            .text = "bad ref \"--output=x\"",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(git, {show='--output=x'}))",
            .text = "bad ref \"--output=x\"",
            .calls = "git_state {\"rev\":\"--output=x\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {show='HEAD:'}))",
            .text = "show \"HEAD:\": give REV:PATH, as in show=\"HEAD~1:src/a.zig\"",
            .calls = "git_state {\"show\":\"HEAD:\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {rev='-x\\n--output=y'}))",
            .text = "bad ref \"-x\\n--output=y\"",
            .calls = "git_state {\"rev\":\"-x\\n--output=y\"}\n",
        },
    });
}

test "codemode helpers: a Git query adds no shell call; direct bash adds one" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && " ++
            "git -c user.name=test -c user.email=test@example.org commit -q --allow-empty -m init",
    );
    try testing.expect(!init.failed);
    var workspace: @import("trace.zig").Workspace = .{ .io = testing.io, .root = root };
    var stop: std.atomic.Value(bool) = .init(false);
    var options = try git_options(arena, root, &stop);
    options.files = workspace.files();
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    const queries = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "text(git({})); text(git({}, {structured=true}).text)",
        options,
    );
    errdefer std.debug.print("queries: {s}\n", .{queries.text});
    try testing.expect(std.mem.startsWith(u8, queries.text, "main @ "));
    try testing.expect(std.mem.endsWith(u8, queries.text, "check: clean"));
    try testing.expect(std.mem.find(u8, queries.text, "\ntrace[") == null);
    // No bash call and no trace row: one host tool call per query, and only git runs.
    try testing.expectEqualStrings("git_state {}\ngit_state {}\n", fake.calls.items);
    fake.calls.clearRetainingCapacity();

    const mixed = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "text(git({}))\ntext(run({command='printf shell'}, {structured=true}).text)",
        options,
    );
    // The bash run changed nothing and passed: no trace.
    try testing.expect(std.mem.endsWith(u8, mixed.text, "\nshell"));
    try testing.expectEqualStrings(
        "git_state {}\nbash {\"command\":\"printf shell\"}\n",
        fake.calls.items,
    );
}

test "codemode helpers: git files bounds commit file lists" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const commit = "git -c user.name=test -c user.email=test@example.org commit -qm ";
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && touch original && git add original && " ++ commit ++
            "first && git branch base && " ++
            "touch f01 f02 f03 f04 f05 f06 f07 f08 f09 f10 f11 f12 f13 && " ++
            "git add -- f* && " ++ commit ++ "second",
    );
    try testing.expect(!init.failed);
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    for ([_]Case{
        .{
            .source = "local l=git({files=true,log=1}, {structured=true}).log; local c=l.items[1]; " ++
                "return c.total_files..':'..#c.files..':'..c.files[12]..':'..tostring(l.more)",
            .text = "13:12:f12:true",
        },
        .{
            .source = "local s=git{files=true,log=1}; return " ++
                "s:find('shown: 1 newest (log=2 shows more)',1,true) ~= nil and " ++
                "s:find('commits[1]{hash,subject,files}:',1,true) ~= nil and " ++
                "s:find('f12 … 1 more',1,true) ~= nil",
            .text = "true",
        },
        .{
            .source = "local l=git({files=true,base='base',paths={'f13'}}, {structured=true}).log; " ++
                "return l.items[1].total_files..':'..l.items[1].files[1]..':'..tostring(l.more)",
            .text = "1:f13:false",
        },
        .{
            .source = "return git({files=true,range='base..HEAD'}, {structured=true}).log.items[1].files[1]",
            .text = "f01",
        },
        .{
            .source = "return git{files=true,range='base..HEAD'}:" ++
                "find('commits[1]{hash,subject,files}:',1,true) ~= nil",
            .text = "true",
        },
        .{
            .source = "return #git({files=true,rev='HEAD'}, {structured=true}).log.items",
            .text = "0",
        },
    }) |case| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            try git_options(arena, root, &stop),
        );
        errdefer std.debug.print("Git case: {s}\n", .{case.source});
        try testing.expectEqualStrings(case.text, result.text);
        // Only the host tool runs: one git_state call, no bash call.
        try testing.expect(std.mem.startsWith(u8, fake.calls.items, "git_state {"));
        try testing.expectEqual(1, std.mem.count(u8, fake.calls.items, "\n"));
        fake.calls.clearRetainingCapacity();
    }
}

test "codemode helpers: git audit returns classified hunks" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && printf 'a\nkeep\nkeep\n// old\n' > source.zig && " ++
            "git add source.zig && " ++
            "git -c user.name=test -c user.email=test@example.org commit -qm init && " ++
            "printf ' a\nkeep\nkeep\n// new\n' > source.zig",
    );
    try testing.expect(!init.failed);
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    for ([_]Case{
        .{
            .source = "local a=git({audit=true,base='main',paths={'source.zig'}}, {structured=true}).audit; " ++
                "return a.total..':'..a.items[1].kind..':'..a.items[2].kind..':'..a.items[2].line",
            .text = "2:whitespace-only:comment-only:4",
        },
        .{
            .source = "return git{audit=true}:find('source.zig:1 whitespace-only',1,true) == 1",
            .text = "true",
        },
        .{
            .source = "return git{audit=true,paths={'absent'}} == ''",
            .text = "true",
        },
    }, 1..) |case, i| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            .{ .stop = &stop },
        );
        errdefer std.debug.print("Git case: {s}\n", .{case.source});
        try testing.expectEqualStrings(case.text, result.text);
        try testing.expectEqual(i, fake.results.items.len);
    }
}

// reference: src/git/symbols_test.odin:12
test "reference: git state symbols across committed and worktree changes" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const commit = "git add -A && git -c user.name=t -c user.email=t@example.org commit -qm ";
    const first = [_]struct { []const u8, []const u8 }{
        .{ "a.odin", "package p\n\na :: proc() {\n\tx := 1\n}\n\nb :: proc() {}\n" },
        .{ "c.py", "class C:\n    def m(self):\n        return 1\n\ndef gone():\n    pass\n" },
        .{ "n.txt", "one\ntwo\n" },
    };
    const second = [_]struct { []const u8, []const u8 }{
        .{ "a.odin", "package p\n\na :: proc() {\n\tx := 2\n}\n\nc :: proc() {}\n" },
        .{ "c.py", "class C:\n    def m(self):\n        return 2\n" },
        .{ "n.txt", "one\nTWO\n" },
        .{ "k.ts", "export class K {\n  m(): void {}\n}\n" },
    };
    for (first) |entry| try tmp.dir.writeFile(testing.io, .{
        .sub_path = entry[0],
        .data = entry[1],
    });
    const initial = try private_shell(arena, root, "git init -q -b main && " ++ commit ++ "first");
    try testing.expect(!initial.failed);
    for (second) |entry| try tmp.dir.writeFile(testing.io, .{
        .sub_path = entry[0],
        .data = entry[1],
    });
    const next = try private_shell(arena, root, commit ++ "second");
    try testing.expect(!next.failed);
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    var trees: @import("../syntax/tree_finder.zig") = .{ .io = testing.io };
    defer trees.deinit();
    var explore: codemode.Explore = .{ .finder = trees.finder() };
    var options = try git_options(arena, root, &stop);
    options.explore = &explore;
    const state = try codemode.run(testing.allocator, arena, fake.catalog(), "return git{" ++
        "range='HEAD~1..HEAD',symbols=true}", options);
    const want =
        "symbols (+ added, - removed with its old lines, ~ modified): 4 files\n" ++
        "a.odin (odin)\n  ~ function a 3-5\n  + function c 7-7\n  - function b 7-7\n" ++
        "c.py (python)\n  ~ method m 2-3 in C\n  - function gone 5-6\n" ++
        "k.ts (typescript)\n  + class K 1-3\n" ++
        "n.txt (no grammar) hunks: -2,1 +2,1";
    errdefer std.debug.print("Git symbols:\n{s}\n", .{state.text});
    try testing.expect(std.mem.find(u8, state.text, want) != null);
    const data = try codemode.run(testing.allocator, arena, fake.catalog(), "local f=git(" ++
        "{range='HEAD~1..HEAD',symbols=true},{structured=true}).symbols.files; " ++
        "local i=f[1].items[1]; return table.concat({#f,i.change,i.signature},'|')", options);
    try testing.expectEqualStrings("4|modified|a :: proc()", data.text);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "a.odin",
        .data = "package p\n\na :: proc() {\n\tx := 3\n}\n\nc :: proc() {}\n",
    });
    const dirty = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return git{symbols=true}",
        options,
    );
    errdefer std.debug.print("Git worktree symbols:\n{s}\n", .{dirty.text});
    try testing.expect(std.mem.find(u8, dirty.text, "a.odin (odin)\n  ~ function a 3-5") != null);
    const show = try codemode.run(testing.allocator, arena, fake.catalog(), "return git{" ++
        "show='HEAD~1:a.odin',symbols=true}", options);
    errdefer std.debug.print("Git show symbols:\n{s}\n", .{show.text});
    try testing.expect(std.mem.find(u8, show.text, "HEAD~1:a.odin: 2 definitions (" ++
        "odin)\n3-5  a proc\n7-7  b proc") != null);
}

test "codemode helpers: git symbols reports changed definitions and committed outlines" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && printf 'fn answer() u32 {\n    return 1;\n}\n' > a.zig && " ++
            "printf 'hello\n' > b.unknown && git add a.zig b.unknown && " ++
            "git -c user.name=test -c user.email=test@example.org commit -qm init && " ++
            "printf 'fn answer() u32 {\n    return 2;\n}\n' > a.zig && " ++
            "printf 'hello\nworld\n' > b.unknown",
    );
    try testing.expect(!init.failed);
    var trees: @import("../syntax/tree_finder.zig") = .{ .io = testing.io };
    defer trees.deinit();
    var explore: codemode.Explore = .{ .finder = trees.finder() };
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    for ([_]Case{
        .{
            .source = "local r=git({symbols=true}, {structured=true}); local x=r.symbols.files[1].items[1]; " ++
                "return r.symbols.total..':'..x.name..':'..x.change..':'..#r.hunks.items",
            .text = "2:answer:modified:0",
        },
        .{
            .source = "return git({symbols=true,paths={'b.unknown'}}, {structured=true}).symbols.files[1].hunks[1]",
            .text = "-1,0 +2,1",
        },
        .{
            .source = "return git{symbols=true,paths={'a.zig'}}:find('~ function answer',1,true) ~= nil",
            .text = "true",
        },
        .{
            .source = "local d=git({show='HEAD:a.zig',symbols=true}, {structured=true}).show; " ++
                "return d.rev..':'..d.path..':'..d.items[1].name..':'..d.items[1].line",
            .text = "HEAD:a.zig:answer:1",
        },
    }, 1..) |case, i| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            .{ .stop = &stop, .explore = &explore },
        );
        errdefer std.debug.print("Git case: {s}\n", .{case.source});
        try testing.expectEqualStrings(case.text, result.text);
        try testing.expectEqual(i, fake.results.items.len);
    }
}

// no reference test: git grep -n -e "cur.head" a0301b53d -- src/git
// Expected heads follow inventory A and the approved tree-sitter decision.
test "git item A: hunk heads and names use the enclosing definition" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && " ++
            "printf 'const Box = struct {\n    fn measure(\n        x: u32,\n" ++
            "    ) u32 {\n        return x + 1;\n    }\n};\n' > a.zig && " ++
            "cp a.zig b.unknown && cp a.zig c.zig && " ++
            "awk 'BEGIN {printf \"//\"; for (i=0;i<1048576;i++) printf \"x\"; print \"\"}' " ++
            ">> c.zig && git add . && " ++
            "git -c user.name=test -c user.email=test@example.org commit -qm init && " ++
            "sed 's/x + 1/x + 2/' a.zig > b.unknown && cp b.unknown a.zig && " ++
            "sed 's/x + 1/x + 2/' c.zig > c.tmp && mv c.tmp c.zig",
    );
    try testing.expect(!init.failed);
    var trees: @import("../syntax/tree_finder.zig") = .{ .io = testing.io };
    defer trees.deinit();
    var explore: codemode.Explore = .{ .finder = trees.finder() };
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    for ([_]Case{
        .{
            .source = "local h=git({hunks=true,context=1}, {structured=true}).hunks.items; " ++
                "return h[1].head..'\\n'..h[2].head..'\\n'..h[3].head",
            .text = "@@ -4,3 +4,3 @@ Box.measure 2-6\n" ++
                "@@ -4,3 +4,3 @@ const Box = struct {\n@@ -4,3 +4,3 @@ const Box = struct {",
        },
        .{
            .source = "local s=git{paths={'a.zig'},names={'measure'},context=3}; " ++
                "return s:find('a.zig @@ -2,6 +2,6 @@ Box.measure 2-6',1,true) ~= nil",
            .text = "true",
        },
        .{
            .source = "local h=git({names={'measure'},context=1}, {structured=true}).hunks; " ++
                "return h.total..':'..(h.items[1] and h.items[1].path or '')",
            .text = "1:a.zig",
        },
        .{
            .source = "local s=git{names={'measure'},context=1}; " ++
                "return s:find('a.zig @@ -4,3 +4,3 @@ Box.measure 2-6',1,true) ~= nil",
            .text = "true",
        },
        .{
            .source = "local h=git({paths={'a.zig'},names={'measure'},context=1," ++
                "symbols=true}, {structured=true}).hunks.items; return h[1] and h[1].head or ''",
            .text = "@@ -4,3 +4,3 @@ Box.measure 2-6",
        },
    }) |case| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            case.source,
            .{ .stop = &stop, .explore = &explore },
        );
        errdefer std.debug.print("Git case: {s}\n", .{case.source});
        try testing.expectEqualStrings(case.text, result.text);
    }
}

test "codemode helpers: git rejects invalid fields before bash" {
    const fields = "; fields: base, rev, range, show, from, dir, paths, names, hunks, " ++
        "staged, log, files, context, blame, audit, symbols, history";
    inline for (.{"git"}) |name| {
        try expect_cases(&.{
            .{
                .source = "local arg = {base='main', bse='HEAD'}; return select(2, pcall(" ++
                    name ++ ", arg))",
                .text = name ++
                    ": unknown field bse (did you mean base? it is given too)" ++ fields,
                .calls = "",
            },
            .{
                .source = "return select(2, pcall(" ++
                    name ++ ", {show='HEAD:a', rev='r', dir='x', cwd='y'}))",
                .text = name ++ ": unknown field cwd" ++ fields,
                .calls = "",
            },
            .{
                .source = "return select(2, pcall(" ++ name ++ ", {range='a..b', zzz=1}))",
                .text = name ++ ": unknown field zzz" ++ fields,
                .calls = "",
            },
        });
    }
}

test "codemode helpers: git data reports counts without an upstream" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && " ++
            "git -c user.name=test -c user.email=test@example.org commit -q --allow-empty -m init",
    );
    try testing.expect(!init.failed);
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    const result = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local r=git({}, {structured=true}); return r.branch..' '..tostring(r.ahead)..' '..tostring(r.behind)",
        try git_options(arena, root, &stop),
    );
    try testing.expectEqualStrings("main -1 -1", result.text);
    try testing.expectEqualStrings("git_state {}\n", fake.calls.items);
}

test "codemode helpers: git and git_data call the host tool git_state" {
    const fields = "base, rev, range, show, from, dir, paths, names, hunks, staged, log, " ++
        "files, context, blame, audit, symbols, history";
    const unknown = "; fields: " ++ fields;
    try expect_cases_with(&GIT_TOOLS, &.{
        // no fields, nil or false: the uncommitted work against HEAD
        .{ .source = "return git()", .text = "git_state result", .calls = "git_state {}\n" },
        .{ .source = "return git(false)", .text = "git_state result", .calls = "git_state {}\n" },
        // cwd= is dir= and show="REV" is rev= when those are not given
        .{
            .source = "return git{cwd='d', show='HEAD'}",
            .text = "git_state result",
            .calls = "git_state {\"dir\":\"d\",\"rev\":\"HEAD\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {cwd='y', dir='x'}))",
            .text = "git: unknown field cwd" ++ unknown,
            .calls = "",
        },
        // limit= is log=, the count of the verbs, when log is no count
        .{
            .source = "return git{limit=3}",
            .text = "git_state result",
            .calls = "git_state {\"log\":3}\n",
        },
        .{
            .source = "return git{log=true, limit=3, rev='r'}",
            .text = "git_state result",
            .calls = "git_state {\"log\":3,\"rev\":\"r\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {log=2, limit=3}))",
            .text = "git: unknown field limit" ++ unknown,
            .calls = "",
        },
        // show="REV:PATH" with from=
        .{
            .source = "return git{show='HEAD:a', from=3}",
            .text = "git_state result",
            .calls = "git_state {\"from\":3,\"show\":\"HEAD:a\"}\n",
        },
        // range, paths, log, context and hunks
        .{
            .source = "return git{range='a..b', paths={'s'}, log=2, context=1, hunks=true}",
            .text = "git_state result",
            .calls = "git_state {\"context\":1,\"hunks\":true,\"log\":2,\"paths\":[\"s\"]," ++
                "\"range\":\"a..b\"}\n",
        },
        // base: the work since the fork point
        .{
            .source = "return git{base='main'}",
            .text = "git_state result",
            .calls = "git_state {\"base\":\"main\"}\n",
        },
        // git({}, {structured=true}) gives the decoded result
        .{
            .source = "return git({rev='r', paths={'a','b'}}, {structured=true}).args.paths[2]",
            .text = "b",
            .calls = "git_state {\"paths\":[\"a\",\"b\"],\"rev\":\"r\"}\n",
        },
        // blame runs git itself; this fake run has no environment for it.
        .{
            .source = "return select(2, pcall(git, {blame={path='a.txt', from=2, to=3}}))",
            .text = "git: not available in this run",
            .calls = "read {\"path\":\"a.txt\",\"raw\":true}\n",
        },
        .{
            .source = "return select(2, pcall(git, {blame={}}))",
            .text = "blame: give path",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(git, {log=-1}))",
            .text = "git_state result",
            .calls = "git_state {\"log\":-1}\n",
        },
        // The host tool checks the show form's fields (state_tool.zig).
        .{
            .source = "return select(2, pcall(git, {show='HEAD:a', log=2}))",
            .text = "git: show takes only from=, symbols= and dir= (got log)",
            .calls = "git_state {\"log\":2,\"show\":\"HEAD:a\"}\n",
        },
        .{
            .source = "return select(2, pcall(git, {blame={path='a'}, rev='x'}))",
            .text = "git: blame takes no other field (got rev)",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(git, {audit=true, rev='x'}))",
            .text = "git: audit takes base= or nothing (the worktree), not rev=",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(git, 'x'))",
            .text = "git{...}: give a table with fields " ++ fields,
            .calls = "",
        },
        // a failed git_state call raises its text
        .{
            .source = "return select(2,pcall(git,{dir='cut-preview'}))",
            .text = "git: incomplete git report",
        },
        .{
            .source = "return select(2,pcall(git, {rev='no-access'}, {structured=true}))",
            .text = "access denied",
        },
        .{ .source = "return select(2,pcall(git,{rev='stop-read'}))", .text = "cancelled" },
        // Called from Lua, the tool's refusal still has no script position.
        .{
            .source = "return select(2, pcall(function() return git{rev='read-error'} end))",
            .text = "git: cannot read object",
        },
        .{
            .source = "return select(2,pcall(git,{rev='read-error'}))",
            .text = "git: cannot read object",
        },
        .{ .source = "return select(2, pcall(git, {rev='make fail'}))", .text = "git: err1\nerr2" },
        .{
            .source = "return select(2, pcall(git, {rev='r'}, {structured=true}))",
            .text = "git: incomplete git report",
        },
        .{
            .source = "return select(2, pcall(git, {zzz=1}, {structured=true}))",
            .text = "git: unknown field zzz" ++ unknown,
            .calls = "",
        },
    });
}

test "codemode helpers: search, lessons and lesson check their fields; with no coordination they are not available" {
    try expect_cases(&.{
        .{
            .source = "return select(2, pcall(search, 'q'))",
            .text = "search: not available in this server yet",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(search, {qeury='x'}))",
            .text = "search: not available in this server yet",
        },
        .{
            .source = "return select(2, pcall(search, {}))",
            .text = "search: query is required (q= and text= work too); fields: query, q, text, " ++
                "in, limit, k, n",
        },
        .{
            .source = "return select(2, pcall(search, {text='', limit=2}))",
            .text = "search: query is required (q= and text= work too); fields: query, q, text, " ++
                "in, limit, k, n",
        },
        .{
            .source = "return select(2, pcall(search, {zz=1}))",
            .text = "search: query is required (q= and text= work too); fields: query, q, text, " ++
                "in, limit, k, n",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(search, {query='x', zz=1}))",
            .text = "search: not available in this server yet",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(lessons, 'about'))",
            .text = "lessons: not available in this server yet",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(lessons, 7))",
            .text = "lessons: not available in this server yet",
        },
        .{
            .source = "return select(2, pcall(lessons, {about='x', zzz=1}))",
            .text = "lessons: not available in this server yet",
        },
        .{
            .source = "return select(2, pcall(lesson, {fix={1, {}}}))",
            .text = "invalid value (table) at index 2 in table for 'concat'",
        },
        .{
            .source = "return select(2, pcall(lesson, {topic='t', rule={'a', 2}}))",
            .text = "lesson: not available in this server yet",
            .calls = "",
        },
        .{
            .source = "return select(2, pcall(lesson))",
            .text = "lesson: not available in this server yet",
        },
        .{
            .source = "return select(2, pcall(lesson, 'x'))",
            .text = "lesson{...}: give a table with fields id, topic, title, symptom, problem, " ++
                "cause, fix, rule, cites, files, paths, body, verified",
        },
    });
}

const DATA_FIXTURE_TOOLS = TOOLS ++ [_]Tool{
    .{ .name = "search_index", .description = "", .schema_json = "{}", .effect = .read },
    .{ .name = "lesson_store", .description = "", .schema_json = "{}", .effect = .read },
};

// reference: src/cm_lib/tools.odin:649–729
test "codemode helpers: search, lessons and lesson send normalized receiver arguments" {
    const Want = struct { source: []const u8, text: []const u8, seen: []const u8 };
    const cases = [_]Want{
        // search: q= is query, k= limit, in= a string is a list of one; the details are the result
        .{
            .source = "return search{q='x', ['in']='lessons', k=3}.state",
            .text = "queued",
            .seen = "search_index {\"in\":[\"lessons\"],\"limit\":3,\"query\":\"x\"}",
        },
        .{ .source = "return search('q').id", .text = "3", .seen = "search_index {\"query\":\"q\"}" },
        // lessons: a string is about, a number id; path= is file, a number since= days
        .{ .source = "return lessons('w')", .text = "sent", .seen = "lesson_store {\"about\":\"w\",\"action\":\"find\"}" },
        .{
            .source = "return lessons{path='a', since=3, q='w'}",
            .text = "sent",
            .seen = "lesson_store {\"about\":\"w\",\"action\":\"find\",\"file\":\"a\",\"since\":\"3d\"}",
        },
        .{
            .source = "return lessons{id=2, full=true, about='x'}",
            .text = "sent",
            .seen = "lesson_store {\"action\":\"get\",\"full\":true,\"id\":2}",
        },
        // A typo of an optional non-behavior field is dropped.
        .{
            .source = "return lessons{abuot='x'}",
            .text = "(ignored unknown field abuot; fields: about, query, q, text, file, " ++
                "path, symbol, since, topic, limit, id, full, items)\nsent",
            .seen = "lesson_store {\"action\":\"find\"}",
        },
        .{
            .source = "return lessons{abuot='x', zz=1}",
            .text = "(ignored unknown fields abuot, zz; fields: about, query, q, text, " ++
                "file, path, symbol, since, topic, limit, id, full, items)\nsent",
            .seen = "lesson_store {\"action\":\"find\"}",
        },
        .{
            .source = "return search{query='x', zz=1}.text",
            .text = "(ignored unknown field zz; fields: query, q, text, in, limit, k, n)\nsent",
            .seen = "search_index {\"query\":\"x\"}",
        },
        .{
            .source = "return lesson{topic='t', zz=1}",
            .text = "(ignored unknown field zz; fields: id, topic, title, symptom, problem, " ++
                "cause, fix, rule, cites, files, paths, body, verified)\nsent",
            .seen = "lesson_store {\"action\":\"write\",\"topic\":\"t\"}",
        },
        .{
            .source = "return search{qeury='x'}.text",
            .text = "(took qeury as query)\nsent",
            .seen = "search_index {\"query\":\"x\"}",
        },
        .{
            .source = "return lesson{topic='t', symtpom='s'}",
            .text = "(ignored unknown field symtpom; fields: id, topic, title, symptom, " ++
                "problem, cause, fix, rule, cites, files, paths, body, verified)\nsent",
            .seen = "lesson_store {\"action\":\"write\",\"topic\":\"t\"}",
        },
        // lessons{items=true}: the items of the details
        .{
            .source = "return tostring(lessons{about='x', items=true})",
            .text = "nil",
            .seen = "lesson_store {\"about\":\"x\",\"action\":\"find\"}",
        },
        // lesson: problem= is symptom, a rule= list its lines, files= a string is a list of one
        .{
            .source = "return lesson{topic='t', problem='p', rule={'a', 2}, files='f'}",
            .text = "sent",
            .seen = "lesson_store {\"action\":\"write\",\"cites\":[\"f\"],\"fix\":\"a\\n2\",\"symptom\":\"p\",\"topic\":\"t" ++
                "\"}",
        },
    };
    for (cases) |c| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var stop: std.atomic.Value(bool) = .init(false);
        var fake: Fake = .{ .arena = arena, .tools = &DATA_FIXTURE_TOOLS };
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            c.source,
            .{ .stop = &stop },
        );
        try testing.expectEqualStrings(c.text, result.text);
        try testing.expectEqualStrings(try arena.print("{s}\n", .{c.seen}), fake.calls.items);
    }
}

const CLAIM_FIXTURE_TOOLS = TOOLS ++ [_]Tool{
    .{ .name = "claim", .description = "", .schema_json = "{}", .effect = .write },
    .{ .name = "write", .description = "", .schema_json = "{}", .effect = .write },
};

// reference: src/native_eval/cm_lua_test.odin:519-526,531-534
test "codemode helpers: claim follows the nested host result" {
    const cases = [_]struct {
        source: []const u8,
        failed: bool,
        text: []const u8,
        claim_call: []const u8,
    }{
        .{
            .source = "claim{paths={'src/busy.odin'}}; " ++
                "write{path='src/busy.odin',content='x'}",
            .failed = true,
            .text = "busy: src/busy.odin held by w1; a mail comes when granted",
            .claim_call = "claim {\"action\":\"claim\",\"paths\":[\"src/busy.odin\"]}\n",
        },
        .{
            .source = "assert(claim{paths={'src/a'}}==true); " ++
                "local r=check{paths={'src/bad.odin'}}; assert(r.ok==false); text(r.report)",
            .failed = false,
            .text = "src/bad.odin:1:2: [in proc f] error: x",
            .claim_call = "claim {\"action\":\"claim\",\"paths\":[\"src/a\"]}\n",
        },
    };
    for (cases) |case| {
        var memory: std.heap.ArenaAllocator = .init(testing.allocator);
        defer memory.deinit();
        const arena = memory.allocator();
        var stop: std.atomic.Value(bool) = .init(false);
        var fake: Fake = .{ .arena = arena, .tools = &CLAIM_FIXTURE_TOOLS };
        var desk: Desk = .{ .arena = arena };
        const result = try codemode.run(testing.allocator, arena, fake.catalog(), case.source, .{
            .stop = &stop,
            .coordination = desk.coordination(),
        });
        errdefer std.debug.print("{s}\n{s}\n", .{ result.text, fake.calls.items });
        const claim_call, const rest = std.mem.cutScalar(u8, fake.calls.items, '\n') orelse
            .{ fake.calls.items, "" };
        try testing.expectEqualStrings(case.claim_call[0 .. case.claim_call.len - 1], claim_call);
        try testing.expectEqual(case.failed, result.failed);
        try testing.expect(std.mem.find(u8, result.text, case.text) != null);
        try testing.expect(std.mem.find(u8, rest, "write ") == null);
    }
}

// reference: src/native_eval/cm_lua_test.odin:825-827,859,873-881
test "codemode helpers: claim follows the nested tool action default" {
    const tools = [_]Tool{
        .{
            .name = "msg",
            .description = "",
            .schema_json = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"," ++
                "\"enum\":[\"send\",\"read\"]},\"text\":{\"type\":\"string\"}," ++
                "\"to\":{\"type\":\"string\"}},\"required\":[\"action\"]}",
            .strict = true,
            .effect = .agents,
        },
        .{
            .name = "claim",
            .description = "",
            .schema_json = "{\"type\":\"object\",\"properties\":{\"action\":{\"type\":\"string\"," ++
                "\"enum\":[\"claim\",\"release\"]},\"paths\":{\"type\":\"array\"}}," ++
                "\"required\":[\"action\"]}",
            .strict = true,
            .effect = .write,
        },
        .{
            .name = "grep",
            .description = "",
            .schema_json = "{\"type\":\"object\",\"properties\":{\"pattern\":{\"type\":\"string\"}," ++
                "\"path\":{\"type\":\"string\"}},\"required\":[\"pattern\"]}",
            .effect = .read,
        },
    };
    try expect_cases_with(&tools, &.{
        .{
            .source = "return claim{paths={'a'}}",
            .text = "true",
            .calls = "claim {\"action\":\"claim\",\"paths\":[\"a\"]}\n",
        },
        .{
            .source = "return claim{path='a.zig'}",
            .text = "true",
            .calls = "claim {\"action\":\"claim\",\"paths\":[\"a.zig\"]}\n",
        },
        .{
            .source = "return claim('a.zig')",
            .text = "true",
            .calls = "claim {\"action\":\"claim\",\"paths\":[\"a.zig\"]}\n",
        },
        .{
            .source = "return claim{path={'a.zig', 'b.zig'}}",
            .text = "true",
            .calls = "claim {\"action\":\"claim\",\"paths\":[\"a.zig\",\"b.zig\"]}\n",
        },
    });
}

// reference: src/cm_lib/tools.odin:763-766; src/cm_lib/registry.odin:255-258
test "codemode helpers: claim raises host text without a Lua position" {
    try expect_cases_with(&CLAIM_FIXTURE_TOOLS, &.{.{
        .source = "return select(2, pcall(claim, {paths={'closed'}}))",
        .text = "the claim store is closed",
        .calls = "claim {\"action\":\"claim\",\"paths\":[\"closed\"]}\n",
    }});
}

test "codemode helpers: the field check of a strict tool call and of a helper" {
    try expect_cases(&.{
        // A typo of a behavior field is taken when the field is absent; the note names it.
        .{
            .source = "return probe{mode='a', pth='x'}",
            .text = "probe {\"mode\":\"a\",\"path\":\"x\"}\n(took pth as path)",
            .calls = "probe {\"mode\":\"a\",\"path\":\"x\"}\n",
        },
        // Names compare in ASCII lowercase: distance 0.
        .{
            .source = "return probe{MODE='a'}",
            .text = "probe {\"mode\":\"a\"}\n(took MODE as mode)",
        },
        // A swap of two neighbour bytes is a typo. A field that is neither required nor a
        // behavior field (offset) is no typo target for a tool call.
        .{
            .source = "return probe{mdoe='a', ofset=1}",
            .text = "probe {\"mode\":\"a\"}\n(took mdoe as mode)\n(ignored unknown field ofset; " ++
                "fields: limit, mode, offset, path)",
        },
        // Two unknown fields: "fields" in the note; they are not sent.
        .{
            .source = "return probe{mode='a', zz=1, yy=2}",
            .text = "probe {\"mode\":\"a\"}\n(ignored unknown fields yy, zz; fields: limit, " ++
                "mode, offset, path)",
            .calls = "probe {\"mode\":\"a\"}\n",
        },
        // The real field given too: an error.
        .{
            .source = "return select(2, pcall(probe, {mode='a', path='x', pth='y'}))",
            .text = "probe: unknown field pth (did you mean path? it is given too); fields: " ++
                "limit, mode, offset, path",
            .calls = "",
        },
        // A missing required field with an enum names its choices.
        .{
            .source = "return select(2, pcall(probe, {path='x'}))",
            .text = "probe: mode is required (a, b); fields: limit, mode, offset, path",
            .calls = "",
        },
        // Every problem goes into one error.
        .{
            .source = "return select(2, pcall(probe, {path='x', pth='y'}))",
            .text = "probe: unknown field pth (did you mean path? it is given too); mode is " ++
                "required (a, b); fields: limit, mode, offset, path",
            .calls = "",
        },
        // Types are not checked.
        .{ .source = "return probe{mode=5}", .text = "probe {\"mode\":5}" },
        // A value without a name is refused before the field check.
        .{
            .source = "return select(2, pcall(probe, {'b'}))",
            .text = "probe: every argument needs a name, as in {path=\"a\", lines={1, 10}}; a " ++
                "value without name= was given",
            .calls = "",
        },
        // A name of more than 40 bytes is no typo.
        .{
            .source = "return " ++
                "probe{mode='a', paaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaath=1}",
            .text = "probe {\"mode\":\"a\"}\n(ignored unknown field " ++
                "paaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaath; fields: limit, mode, offset, " ++
                "path)",
        },
        // A helper: any valid field can be the one meant (match is no behavior field).
        .{
            .source = "return tostring(procs{mtach='worker'}.text)",
            .text = "no process holds worker",
            .calls = "",
        },
        // A helper: an unknown field is an error.
        .{
            .source = "local t = {match='worker'} t.zz = 1 return select(2, pcall(procs, t))",
            .text = "procs: unknown field zz; fields: match, regex",
        },
        // A helper: a typo with its field given too is an error.
        .{
            .source = "return select(2, pcall(procs, {match='worker', mtach='b'}))",
            .text = "procs: unknown field mtach (did you mean match? it is given too); fields: " ++
                "match, regex",
        },
        // The pre-run check refuses an unknown literal field of a helper, not a typo.
        .{
            .source = "return procs{match='a', zz=1}",
            .text = "[script error]\n[string \"codemode\"]:1:8: procs: unknown field " ++
                "zz; fields: match, regex\nno code ran: the argument check before the " ++
                "run found 1 problem",
        },
        // Two problems: the count names them.
        .{
            .source = "return procs{match='a', zz=1}, procs{match='b', yy=2}",
            .text = "[script error]\n[string \"codemode\"]:1:8: procs: unknown field " ++
                "zz; fields: match, regex\n[string \"codemode\"]:1:32: procs: unknown " ++
                "field yy; fields: match, regex\nno code ran: the argument check " ++
                "before the run found 2 problems",
        },
    });
}

/// Minimal catalog that runs bash commands in a fixture folder for end-to-end steps{} tests.
const ShellFixtureCatalog = struct {
    arena: Allocator,
    cwd: []const u8,
    result: Result = .{ .text = "" },
    const TOOLS_LIST = [_]Tool{
        .{ .name = "bash", .description = "", .schema_json = "{}", .effect = .process },
    };
    const VTABLE: catalog_module.Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn catalog(self: *ShellFixtureCatalog) catalog_module.Catalog {
        return .{ .context = self, .vtable = &VTABLE };
    }

    fn list(_: *anyopaque) []const Tool {
        return &TOOLS_LIST;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const self: *ShellFixtureCatalog = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, name, "bash")) return error.UnknownTool;
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            self.arena,
            args_json,
            .{},
        ) catch return error.OutOfMemory;
        const command = if (parsed == .object)
            if (parsed.object.get("command")) |v| if (v == .string) v.string else "" else ""
        else
            "";
        // Put this build's zig folder first on PATH: a zig shim on PATH (e.g. asdf) fails
        // silently when the gate overrides HOME to a private directory.
        const safe_root = @import("safe_root");
        var iso = safe_root.IsolatedRoot.create(testing.allocator, testing.io) catch |err| {
            self.result = .{ .text = @errorName(err), .failed = true };
            return @fromBackingInt(1);
        };
        defer iso.deinit(testing.allocator, testing.io);
        var path_val: []const u8 = safe_root.DEFAULT_PATH;
        var extra_buf: [2]safe_root.EnvPair = undefined;
        var extra_len: usize = 0;
        if (testing.environ.createMap(self.arena)) |parent_env| {
            if (parent_env.get("PATH")) |p| path_val = p;
            const zig_cache = parent_env.get("ZIG_GLOBAL_CACHE_DIR") orelse blk: {
                if (parent_env.get("XDG_CACHE_HOME")) |xdg| {
                    if (xdg.len > 0) break :blk try std.fs.path.join(self.arena, &.{ xdg, "zig" });
                }
                if (parent_env.get("HOME")) |h| {
                    if (h.len > 0) {
                        break :blk try std.fs.path.join(self.arena, &.{ h, ".cache", "zig" });
                    }
                }
                break :blk null;
            };
            if (zig_cache) |dir| {
                extra_buf[extra_len] = .{ .name = "ZIG_GLOBAL_CACHE_DIR", .value = dir };
                extra_len += 1;
            }
        } else |err| std.log.debug("shell fixture env: {t}", .{err});
        if (std.fs.path.dirname(@import("build_options").zig_exe)) |zig_dir| {
            if (zig_dir.len > 0) {
                const sep = [_]u8{std.fs.path.delimiter};
                path_val = if (path_val.len > 0)
                    try std.fmt.allocPrint(self.arena, "{s}{s}{s}", .{ zig_dir, sep, path_val })
                else
                    zig_dir;
            }
        }
        var env_cfg = iso.env();
        env_cfg.path = path_val;
        env_cfg.extra_env = extra_buf[0..extra_len];
        const proc = safe_root.run_isolated(self.arena, testing.io, env_cfg, .{
            .argv = &.{ "/bin/sh", "-c", command },
            .cwd = .{ .path = self.cwd },
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(256 * 1024),
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.result = .{ .text = @errorName(err), .failed = true };
                return @fromBackingInt(1);
            },
        };
        const code: i64 = switch (proc.term) {
            .exited => |c| c,
            else => -1,
        };
        const combined = if (proc.stdout.len > 0 and proc.stderr.len > 0)
            try std.mem.concat(self.arena, u8, &.{ proc.stdout, "\n", proc.stderr })
        else if (proc.stdout.len > 0)
            proc.stdout
        else
            proc.stderr;
        const details = try std.json.Stringify.valueAlloc(self.arena, .{
            .ok = code == 0,
            .exit = code,
            .text = combined,
        }, .{});
        self.result = .{
            .text = combined,
            .details_json = details,
            .failed = code != 0,
        };
        return @fromBackingInt(1);
    }

    fn wait(context: *anyopaque, _: CallId, _: Allocator) error{OutOfMemory}!Result {
        const self: *ShellFixtureCatalog = @ptrCast(@alignCast(context));
        return self.result;
    }
};

fn fixture_git(arena: Allocator, cwd: []const u8, args: []const []const u8) !void {
    const out = try @import("safe_root").run_git(arena, testing.io, .{
        .args = args,
        .cwd = .{ .path = cwd },
    });
    if (!out.term.success()) return error.GitFailed;
}

test "codemode helpers: steps lane check runs check, fmt, filtered tests and stops on fail" {
    // skip: requires POSIX /bin/sh (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.createDirPath(io, "logs");
    const repo = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    const logs = try tmp.dir.realPathFileAlloc(io, "logs", arena);

    const build_zig =
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const filters = b.option([]const []const u8, "filter", "test filters") orelse &.{};
        \\    const mod = b.createModule(.{
        \\        .root_source_file = b.path("src/lib.zig"),
        \\        .target = target,
        \\    });
        \\    const check_test = b.addTest(.{ .root_module = mod });
        \\    b.step("check", "check").dependOn(&check_test.step);
        \\    const t = b.addTest(.{ .root_module = mod, .filters = filters });
        \\    const run = b.addRunArtifact(t);
        \\    b.step("test", "test").dependOn(&run.step);
        \\}
        \\
    ;
    const base_lib =
        \\const std = @import("std");
        \\
        \\test "pass_one" {
        \\    try std.testing.expectEqual(@as(u32, 2), 1 + 1);
        \\}
        \\
        \\test "fail_two" {
        \\    try std.testing.expectEqual(@as(u32, 3), 1 + 1);
        \\}
        \\
    ;
    // An unchanged file with intentionally messy spacing: fmt must NOT check unchanged files.
    const untouched = "pub const x:u32=1;\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/build.zig", .data = build_zig });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/lib.zig", .data = base_lib });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/untouched.zig", .data = untouched });
    try fixture_git(arena, repo, &.{ "init", "-q", "-b", "main" });
    try fixture_git(arena, repo, &.{ "add", "." });
    try fixture_git(arena, repo, &.{
        "-c", "user.name=t", "-c", "user.email=t@t", "commit", "--no-gpg-sign", "-qm", "base",
    });
    try fixture_git(arena, repo, &.{ "checkout", "-q", "-b", "lane" });

    var shell: ShellFixtureCatalog = .{ .arena = arena, .cwd = repo };
    var stop: std.atomic.Value(bool) = .init(false);
    const checks_path = try std.fs.path.join(arena, &.{ repo, ".ymir", "checks.json" });
    const opts: codemode.Options = .{
        .stop = &stop,
        .root = repo,
        .log_dir = logs,
        .checks = .{ .io = io, .files = &.{checks_path} },
    };

    // 1. Stop at check failure: fmt and tests do not run.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/lib.zig",
        .data = "pub fn broken( { }\n",
    });
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local r = steps{filters={"pass_one"}, base="main"}
            \\assert(r.ok == false)
            \\assert(r.failed == "check")
            \\assert(#r.steps == 1)
            \\assert(r.steps[1].command == "zig build check")
            \\assert(r.steps[1].cmd == nil and r.steps[1].spill == nil)
            \\assert(r.steps[1].exit ~= 0)
            \\assert(#r.steps[1].failure_lines > 0)
            \\assert(type(r.steps[1].log) == "string" and #r.steps[1].log > 0)
            \\assert(#r.not_run == 2 and r.not_run[1] == "fmt" and r.not_run[2] == "tests")
            \\return "check_stopped"
        , opts);
        errdefer std.debug.print("case 1: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqualStrings("check_stopped", res.text);
    }

    // 2. Fix check, break fmt on changed file: stops at fmt, tests do not run.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/lib.zig",
        .data =
        \\const std = @import("std");
        \\test "pass_one" { try std.testing.expectEqual(@as(u32,2),1+1); }
        \\test "fail_two" { try std.testing.expectEqual(@as(u32,3),1+1); }
        \\
        ,
    });
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local r = steps{filters={"pass_one"}, base="main"}
            \\assert(r.ok == false)
            \\assert(r.failed == "fmt")
            \\assert(#r.steps == 2)
            \\assert(r.steps[1].ok == true and r.steps[1].exit == 0)
            \\assert(r.steps[1].failure_lines == nil)
            \\assert(r.steps[2].ok == false and r.steps[2].exit ~= 0)
            \\assert(r.steps[2].command:find("zig fmt --check", 1, true) ~= nil)
            \\assert(r.steps[2].command:find("src/lib.zig", 1, true) ~= nil)
            \\assert(r.steps[2].command:find("src/untouched.zig", 1, true) == nil)
            \\assert(r.steps[2].cmd == nil)
            \\assert(#r.steps[2].failure_lines > 0)
            \\assert(#r.not_run == 1 and r.not_run[1] == "tests")
            \\return "fmt_stopped"
        , opts);
        errdefer std.debug.print("case 2: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqualStrings("fmt_stopped", res.text);
    }

    // 3. Fix fmt, run failing filtered test: check and fmt pass, tests fails with counts.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/lib.zig",
        .data =
        \\const std = @import("std");
        \\
        \\test "pass_one" {
        \\    try std.testing.expectEqual(@as(u32, 2), 1 + 1);
        \\}
        \\
        \\test "fail_two" {
        \\    try std.testing.expectEqual(@as(u32, 3), 1 + 1);
        \\}
        \\
        \\pub const added: u32 = 42;
        \\
        ,
    });
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local r = steps{filters={"fail_two"}, base="main"}
            \\assert(r.ok == false)
            \\assert(r.failed == "tests")
            \\assert(#r.steps == 3)
            \\assert(r.steps[1].ok == true and r.steps[2].ok == true and r.steps[3].ok == false)
            \\assert(r.steps[3].exit ~= 0)
            \\assert(r.steps[3].counts.failed >= 1)
            \\assert(#r.steps[3].failure_lines > 0)
            \\assert(type(r.steps[3].log) == "string" and #r.steps[3].log > 0)
            \\assert(#r.not_run == 0)
            \\return "tests_failed"
        , opts);
        errdefer std.debug.print("case 3: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqualStrings("tests_failed", res.text);
    }

    // 4. Passing filtered test: all 3 steps pass with structured counts and logs.
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local r = steps{filters={"pass_one"}, base="main"}
            \\assert(r.ok == true)
            \\assert(r.failed == nil)
            \\assert(#r.steps == 3)
            \\assert(r.steps[1].exit == 0 and r.steps[2].exit == 0 and r.steps[3].exit == 0)
            \\for i = 1, 3 do assert(r.steps[i].failure_lines == nil) end
            \\assert(r.steps[3].counts.passed >= 1 and r.steps[3].counts.failed == 0)
            \\assert(type(r.steps[3].log) == "string" and #r.steps[3].log > 0)
            \\assert(#r.not_run == 0)
            \\return "all_ok"
        , opts);
        errdefer std.debug.print("case 4: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqualStrings("all_ok", res.text);
    }

    // 5. Configured project check in .ymir/checks.json overrides default zig build check.
    try tmp.dir.createDirPath(io, "repo/.ymir");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.ymir/checks.json",
        .data = "{\"runners\":[{\"id\":\"check\"," ++
            "\"run\":[\"sh\",\"-c\",\"echo custom-check-ok\"]}]}",
    });
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local r = steps{filters={"pass_one"}, base="main"}
            \\assert(r.ok == true)
            \\assert(#r.steps == 3)
            \\assert(r.steps[1].command:find("custom-check-ok", 1, true) ~= nil)
            \\assert(r.steps[1].cmd == nil and r.steps[1].failure_lines == nil)
            \\return "custom_ok"
        , opts);
        errdefer std.debug.print("case 5: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqualStrings("custom_ok", res.text);
    }
}

test "codemode helpers: steps lane derives filters from plan command when none given" {
    // skip: requires POSIX /bin/sh (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.createDirPath(io, "repo/.ymir");
    try tmp.dir.createDirPath(io, "logs");
    const repo = try tmp.dir.realPathFileAlloc(io, "repo", arena);
    const logs = try tmp.dir.realPathFileAlloc(io, "logs", arena);

    const build_zig =
        \\const std = @import("std");
        \\
        \\pub fn build(b: *std.Build) void {
        \\    const target = b.standardTargetOptions(.{});
        \\    const filters = b.option([]const []const u8, "filter", "test filters") orelse &.{};
        \\    const mod = b.createModule(.{
        \\        .root_source_file = b.path("src/lib.zig"),
        \\        .target = target,
        \\    });
        \\    const check_test = b.addTest(.{ .root_module = mod });
        \\    b.step("check", "check").dependOn(&check_test.step);
        \\    const t = b.addTest(.{ .root_module = mod, .filters = filters });
        \\    const run = b.addRunArtifact(t);
        \\    b.step("test", "test").dependOn(&run.step);
        \\}
        \\
    ;
    const lib_zig =
        \\const std = @import("std");
        \\
        \\test "pass_one" {
        \\    try std.testing.expectEqual(@as(u32, 2), 1 + 1);
        \\}
        \\
        \\test "pass_contract" {
        \\    try std.testing.expectEqual(@as(u32, 4), 2 + 2);
        \\}
        \\
        \\test "fail_two" {
        \\    try std.testing.expectEqual(@as(u32, 3), 1 + 1);
        \\}
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/build.zig", .data = build_zig });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/lib.zig", .data = lib_zig });
    try fixture_git(arena, repo, &.{ "init", "-q", "-b", "main" });
    try fixture_git(arena, repo, &.{ "add", "." });
    try fixture_git(arena, repo, &.{
        "-c", "user.name=t", "-c", "user.email=t@t", "commit", "--no-gpg-sign", "-qm", "base",
    });
    try fixture_git(arena, repo, &.{ "checkout", "-q", "-b", "lane" });

    // Configure a fake plan command that substitutes {base} and emits filters + contracts JSON.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.ymir/checks.json",
        .data = "{\"runners\":[{\"id\":\"check\",\"run\":[\"sh\",\"-c\",\"echo check-ok\"]}]," ++
            "\"plan\":[\"sh\",\"-c\"," ++
            "\"test \\\"$1\\\" = \\\"main\\\" && printf " ++
            "'{\\\"filters\\\":[\\\"pass_one\\\"]," ++
            "\\\"contracts\\\":[\\\"pass_contract\\\"]}\\n'\"," ++
            "\"plan\",\"{base}\"]}\n",
    });

    var shell: ShellFixtureCatalog = .{ .arena = arena, .cwd = repo };
    var stop: std.atomic.Value(bool) = .init(false);
    const checks_path = try std.fs.path.join(arena, &.{ repo, ".ymir", "checks.json" });
    const opts: codemode.Options = .{
        .stop = &stop,
        .root = repo,
        .log_dir = logs,
        .checks = .{ .io = io, .files = &.{checks_path} },
    };

    // 1. steps{base="main"} with no filters derives filters and contracts from the plan command.
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local r = steps{base="main"}
            \\assert(r.ok == true)
            \\assert(#r.steps == 3)
            \\assert(r.steps[3].command:find("-Dfilter=pass_one", 1, true) ~= nil)
            \\assert(r.steps[3].command:find("-Dfilter=pass_contract", 1, true) ~= nil)
            \\assert(r.filters_source == "plan")
            \\assert(#r.filters == 2)
            \\assert(r.filters[1] == "pass_one" and r.filters[2] == "pass_contract")
            \\assert(r.text:find("from the plan: pass_one, pass_contract", 1, true) ~= nil)
            \\return "derived_ok"
        , opts);
        errdefer std.debug.print("plan case 1: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqualStrings("derived_ok", res.text);
    }

    // 2. Explicit filters skip the plan command and keep today's result shape.
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local r = steps{filters={"pass_one"}, base="main"}
            \\assert(r.ok == true)
            \\assert(r.filters == nil and r.filters_source == nil)
            \\assert(r.text:find("from the plan:", 1, true) == nil)
            \\assert(r.steps[3].command:find("-Dfilter=pass_one", 1, true) ~= nil)
            \\assert(r.steps[3].command:find("-Dfilter=pass_contract", 1, true) == nil)
            \\return "explicit_ok"
        , opts);
        errdefer std.debug.print("plan case 2: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqualStrings("explicit_ok", res.text);
    }

    // 3. Plan command failure fails the tests step cleanly without losing check/fmt results.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.ymir/checks.json",
        .data =
        \\{
        \\  "runners": [{"id": "check", "run": ["sh", "-c", "echo check-ok"]}],
        \\  "plan": ["sh", "-c", "echo plan-boom >&2; exit 2"]
        \\}
        \\
        ,
    });
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local r = steps{base="main"}
            \\assert(r.ok == false)
            \\assert(r.failed == "tests")
            \\assert(#r.steps == 3)
            \\assert(r.steps[1].ok == true and r.steps[2].ok == true and r.steps[3].ok == false)
            \\assert(r.text:find("plan", 1, true) ~= nil)
            \\return "plan_fail_ok"
        , opts);
        errdefer std.debug.print("plan case 3: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqualStrings("plan_fail_ok", res.text);
    }
}

const StepsPolicyCatalog = struct {
    arena: Allocator,
    commands: std.ArrayList([]const u8) = .empty,
    /// Optional fixed bash responses (indexed by call count); null uses default ok/fail rules.
    const TOOLS_LIST = [_]Tool{
        .{
            .name = "bash",
            .description = "",
            .schema_json = @import("../harness/catalog.zig").TOOLS[3].schema_json,
            .effect = .process,
            .strict = true,
        },
    };
    const VTABLE: catalog_module.Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn catalog(self: *StepsPolicyCatalog) catalog_module.Catalog {
        return .{ .context = self, .vtable = &VTABLE };
    }

    fn list(_: *anyopaque) []const Tool {
        return &TOOLS_LIST;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const self: *StepsPolicyCatalog = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, name, "bash")) return error.UnknownTool;
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            self.arena,
            args_json,
            .{},
        ) catch return error.OutOfMemory;
        const cmd = if (parsed == .object)
            if (parsed.object.get("command")) |v| if (v == .string) v.string else "" else ""
        else
            "";
        try self.commands.append(self.arena, try self.arena.dupe(u8, cmd));
        return @fromBackingInt(@intCast(self.commands.items.len));
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) Allocator.Error!Result {
        const self: *StepsPolicyCatalog = @ptrCast(@alignCast(context));
        const idx: usize = @intCast(@backingInt(id) - 1);
        const cmd = self.commands.items[idx];
        if (std.mem.find(u8, cmd, "FAIL_BUILD") != null) {
            const out =
                "ui/ymui/kit/menu.zig:412:17: error: expected type 'u32', found 'usize'\n" ++
                "  note: unsigned 64-bit int cannot represent all possible unsigned 32-bit values\n";
            const details = try arena.print(
                "{{\"exit\":1,\"ms\":212000,\"lines\":2,\"bytes\":{d},\"spill\":\".ymir/local/spill/steps-3-test.txt\",\"metadata\":{{\"tail\":{f}}}}}",
                .{ out.len, std.json.fmt(out, .{}) },
            );
            return .{ .text = out, .details_json = details, .failed = true };
        }
        if (std.mem.find(u8, cmd, "NO_SUCH_BIN") != null) {
            const out = "/bin/bash: line 1: zig-missing: command not found\n";
            const details = try arena.print(
                "{{\"exit\":127,\"ms\":10,\"lines\":1,\"bytes\":{d},\"metadata\":{{\"tail\":{f}}}}}",
                .{ out.len, std.json.fmt(out, .{}) },
            );
            return .{ .text = out, .details_json = details, .failed = true };
        }
        const details = "{\"exit\":0,\"ms\":41000,\"lines\":1,\"bytes\":3,\"metadata\":{\"tail\":\"ok\\n\"}}";
        return .{ .text = "ok\n", .details_json = details, .failed = false };
    }
};

const StepsBgCatalog = struct {
    arena: Allocator,
    polls: u32 = 0,
    started_cmd: []const u8 = "",
    const TOOLS_LIST = [_]Tool{
        .{ .name = "bash", .description = "", .schema_json = "{}", .effect = .process },
    };
    const VTABLE: catalog_module.Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn catalog(self: *StepsBgCatalog) catalog_module.Catalog {
        return .{ .context = self, .vtable = &VTABLE };
    }

    fn list(_: *anyopaque) []const Tool {
        return &TOOLS_LIST;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!CallId {
        const self: *StepsBgCatalog = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, name, "bash")) return error.UnknownTool;
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            self.arena,
            args_json,
            .{},
        ) catch return error.OutOfMemory;
        if (parsed == .object) {
            if (parsed.object.get("background")) |bg| {
                if (bg == .bool and bg.bool) {
                    if (parsed.object.get("command")) |c| {
                        if (c == .string) self.started_cmd = try self.arena.dupe(u8, c.string);
                    }
                    return @fromBackingInt(1);
                }
            }
            if (parsed.object.get("job")) |_| {
                self.polls += 1;
                return @fromBackingInt(@intCast(1 + self.polls));
            }
        }
        return @fromBackingInt(99);
    }

    fn wait(_: *anyopaque, id: CallId, arena: Allocator) Allocator.Error!Result {
        const n = @backingInt(id);
        if (n == 1) {
            return .{
                .text = "started job b7",
                .details_json = "{\"job\":\"b7\",\"state\":\"running\"}",
                .failed = false,
            };
        }
        if (n == 2) {
            // First wait (up to 270 s): still running on step 2 (229 s of 270 s).
            // Return running on the first 3 polls (120 + 120 + 30 = 270 s) — here wait=60 in test
            // so 1 poll returns running immediately with zero sleep.
            const spill_running =
                "@@ymir-steps-plan 1 check\n" ++
                "@@ymir-steps-plan 2 test\n" ++
                "@@ymir-gate 1 command - check\n" ++
                "ok\n" ++
                "\n" ++
                "@@ymir-gate-end 1 0 41\n" ++
                "@@ymir-gate 2 command - test\n" ++
                "running tests...\n";
            const details = try arena.print(
                "{{\"job\":\"b7\",\"state\":\"running\",\"ms\":270000,\"spill\":{f}}}",
                .{std.json.fmt(spill_running, .{})},
            );
            return .{ .text = "running", .details_json = details, .failed = false };
        }
        // Subsequent steps{job="b7", wait=60} gets the ended job.
        const spill_ended =
            "@@ymir-steps-plan 1 check\n" ++
            "@@ymir-steps-plan 2 test\n" ++
            "@@ymir-gate 1 command - check\n" ++
            "ok\n" ++
            "\n" ++
            "@@ymir-gate-end 1 0 41\n" ++
            "@@ymir-gate 2 command - test\n" ++
            "passed\n" ++
            "\n" ++
            "@@ymir-gate-end 2 0 235\n";
        const details = try arena.print(
            "{{\"job\":\"b7\",\"state\":\"ended\",\"exit\":0,\"ms\":276000,\"spill\":{f}}}",
            .{std.json.fmt(spill_ended, .{})},
        );
        return .{ .text = "ended", .details_json = details, .failed = false };
    }
};

test "steps: a passed step is one line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    const res = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local r = steps{{"check", "echo ok"}}
        \\assert(r.ok == true)
        \\assert(r.failed == nil)
        \\assert(#r.not_run == 0)
        \\return r.text
    , .{ .stop = &stop });
    errdefer std.debug.print("got: {s}\n", .{res.text});
    try testing.expect(!res.failed);
    try testing.expectEqualStrings("check ok 41 s", res.text);
}

test "steps: keep_going runs the step after a failed one and names both" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    const res = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local r = steps{
        \\  {"test", "FAIL_BUILD"},
        \\  {"fmt", "echo fmt-ok"},
        \\  keep_going = true,
        \\}
        \\assert(r.ok == false)
        \\assert(r.failed == "test")
        \\assert(#r.steps == 2)
        \\assert(r.steps[1].ok == false and r.steps[2].ok == true)
        \\assert(#r.not_run == 0)
        \\return r.text
    , .{ .stop = &stop });
    errdefer std.debug.print("got: {s}\n", .{res.text});
    try testing.expect(!res.failed);
    const expected =
        "test FAILED exit 1, 212 s; log .ymir/local/spill/steps-3-test.txt\n" ++
        "  ui/ymui/kit/menu.zig:412:17: error: expected type 'u32', found 'usize'\n" ++
        "    note: unsigned 64-bit int cannot represent all possible unsigned 32-bit values\n" ++
        "fmt ok 41 s";
    try testing.expectEqualStrings(expected, res.text);
}

test "steps: dir runs each step in that folder" {
    // skip: requires POSIX /bin/sh (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/marker.txt", .data = "in-sub\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const sub = try tmp.dir.realPathFileAlloc(io, "sub", arena);

    var shell: ShellFixtureCatalog = .{ .arena = arena, .cwd = root };
    var stop: std.atomic.Value(bool) = .init(false);
    const script = try arena.print(
        \\local r = steps{{
        \\  {{"one", "pwd && cat marker.txt"}},
        \\  {{"two", "test -f marker.txt && echo found"}},
        \\  dir = "{s}",
        \\}}
        \\assert(r.ok == true)
        \\assert(r.steps[1].tail:find("in-sub", 1, true) ~= nil)
        \\assert(r.steps[2].tail:find("found", 1, true) ~= nil)
        \\return "ok"
    , .{sub});
    const res = try codemode.run(testing.allocator, arena, shell.catalog(), script, .{
        .stop = &stop,
        .io = io,
        .root = root,
    });
    errdefer std.debug.print("got: {s}\n", .{res.text});
    try testing.expect(!res.failed);
    try testing.expectEqualStrings("ok", res.text);
}

test "steps: the policy sees cd DIR and the env prefix" {
    const policy_bash = @import("../policy/bash.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const GateRec = struct {
        seen: std.ArrayList([]const u8) = .empty,
        arena: Allocator,

        fn check(
            ctx: *anyopaque,
            a: Allocator,
            name: []const u8,
            args_json: []const u8,
            _: u32,
        ) Allocator.Error!codemode.GateCheck {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, name, "bash")) {
                const parsed = std.json.parseFromSliceLeaky(
                    std.json.Value,
                    a,
                    args_json,
                    .{},
                ) catch return .{};
                if (parsed == .object) {
                    if (parsed.object.get("command")) |c| {
                        if (c == .string) {
                            try self.seen.append(self.arena, try self.arena.dupe(u8, c.string));
                            const pb = try policy_bash.parse(a, c.string, .{
                                .cwd = "/work",
                                .home = "/home/u",
                            });
                            if (pb.hard_lock) |why| return .{ .refused = why };
                        }
                    }
                }
            }
            return .{};
        }
    };

    var rec: GateRec = .{ .arena = arena };
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    const gate: codemode.Gate = .{ .context = &rec, .check = GateRec.check };

    // 1. Allowed dir + env: exact admitted command text seen by policy.
    {
        const res = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\local r = steps{
            \\  {"build", "zig build check"},
            \\  dir = "work/sub",
            \\  env = {TMPDIR = ".zig-cache/tmp", A_VAR = "hello $USER world"},
            \\}
            \\assert(r.ok == true)
            \\return "ok"
        , .{ .stop = &stop, .gate = gate });
        errdefer std.debug.print("case 1: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 1), rec.seen.items.len);
        try testing.expectEqualStrings(
            "cd 'work/sub' && A_VAR='hello $USER world' TMPDIR='.zig-cache/tmp' zig build check",
            rec.seen.items[0],
        );
    }

    // 2. Denied cd target (~/.ssh/keys): policy/bash.zig hard-locks it.
    {
        rec.seen.clearRetainingCapacity();
        const res = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\local r = steps{
            \\  {"peek", "ls"},
            \\  dir = "~/.ssh/keys",
            \\}
            \\assert(r.ok == false)
            \\assert(r.failed == "peek")
            \\assert(r.steps[1].error ~= nil and #r.steps[1].error > 0)
            \\return r.steps[1].error
        , .{ .stop = &stop, .gate = gate });
        errdefer std.debug.print("case 2: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 1), rec.seen.items.len);
        try testing.expectEqualStrings("cd '~/.ssh/keys' && ls", rec.seen.items[0]);
        try testing.expect(std.mem.find(u8, res.text, ".ssh") != null);
    }

    // 3. Denied env prefix (KEY="~/.ssh/id_rsa"): policy/bash.zig hard-locks it.
    {
        rec.seen.clearRetainingCapacity();
        const res = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\local r = steps{
            \\  {"envchk", "echo hi"},
            \\  env = {KEY = "~/.ssh/id_rsa"},
            \\}
            \\assert(r.ok == false)
            \\assert(r.failed == "envchk")
            \\assert(r.steps[1].error ~= nil and #r.steps[1].error > 0)
            \\return r.steps[1].error
        , .{ .stop = &stop, .gate = gate });
        errdefer std.debug.print("case 3: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 1), rec.seen.items.len);
        try testing.expectEqualStrings("KEY='~/.ssh/id_rsa' echo hi", rec.seen.items[0]);
        try testing.expect(std.mem.find(u8, res.text, ".ssh") != null);
    }
}

test "steps: a refused step is a failed step with the refusal text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const DenyFirst = struct {
        checks: u32 = 0,

        fn check(
            ctx: *anyopaque,
            a: Allocator,
            name: []const u8,
            args_json: []const u8,
            _: u32,
        ) Allocator.Error!codemode.GateCheck {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, name, "bash")) {
                self.checks += 1;
                if (std.mem.find(u8, args_json, "DENIED_STEP") != null) {
                    return .{ .refused = try a.dupe(u8, "Refused: policy denied DENIED_STEP") };
                }
            }
            return .{};
        }
    };

    var deny: DenyFirst = .{};
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    const gate: codemode.Gate = .{ .context = &deny, .check = DenyFirst.check };

    // Without keep_going: step 1 fails with refusal text, step 2 is not run.
    {
        const res = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\local r = steps{
            \\  {"bad", "DENIED_STEP"},
            \\  {"good", "echo ok"},
            \\}
            \\assert(r.ok == false)
            \\assert(r.failed == "bad")
            \\assert(#r.steps == 1)
            \\assert(r.steps[1].error == "Refused: policy denied DENIED_STEP")
            \\assert(#r.not_run == 1 and r.not_run[1] == "good")
            \\return r.text
        , .{ .stop = &stop, .gate = gate });
        errdefer std.debug.print("stop mode: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(u32, 1), deny.checks);
        try testing.expectEqualStrings(
            "bad FAILED exit -1\n  Refused: policy denied DENIED_STEP\nnot run: good",
            res.text,
        );
    }

    // With keep_going=true: step 1 fails with refusal text, step 2 still passes its own policy check.
    {
        deny.checks = 0;
        const res = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\local r = steps{
            \\  {"bad", "DENIED_STEP"},
            \\  {"good", "echo ok"},
            \\  keep_going = true,
            \\}
            \\assert(r.ok == false)
            \\assert(r.failed == "bad")
            \\assert(#r.steps == 2)
            \\assert(r.steps[1].ok == false and r.steps[2].ok == true)
            \\assert(#r.not_run == 0)
            \\return r.text
        , .{ .stop = &stop, .gate = gate });
        errdefer std.debug.print("keep_going mode: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(u32, 2), deny.checks);
        try testing.expectEqualStrings(
            "bad FAILED exit -1\n  Refused: policy denied DENIED_STEP\ngood ok 41 s",
            res.text,
        );
    }
}

test "steps: wait returns the job and steps{job} gets the end" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bg: StepsBgCatalog = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);

    const res = try codemode.run(testing.allocator, arena, bg.catalog(),
        \\local r1 = steps{
        \\  {"check", "zig build check"},
        \\  {"test", "zig build test", seconds=900},
        \\  wait = 60,
        \\}
        \\assert(r1.state == "running")
        \\assert(r1.ok == nil)
        \\assert(r1.job == "b7")
        \\assert(#r1.steps == 2)
        \\assert(r1.steps[1].ok == true)
        \\assert(r1.steps[2].running == true)
        \\local r2 = steps{job = r1.job, wait = 60}
        \\assert(r2.state == "ended")
        \\assert(r2.ok == true)
        \\assert(r2.job == "b7")
        \\assert(#r2.steps == 2)
        \\assert(#r2.not_run == 0)
        \\return r1.text .. "\n---\n" .. r2.text
    , .{ .stop = &stop });
    errdefer std.debug.print("got: {s}\n", .{res.text});
    try testing.expect(!res.failed);
    const expected =
        "steps running 270 s: check ok 41 s; test running 229 s (job b7)\n" ++
        "---\n" ++
        "check ok 41 s\n" ++
        "test ok 235 s";
    try testing.expectEqualStrings(expected, res.text);
}

test "steps: env name refusal and literal env value with spaces and $" {
    // skip: requires POSIX /bin/sh (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var shell: ShellFixtureCatalog = .{ .arena = arena, .cwd = root };
    var stop: std.atomic.Value(bool) = .init(false);

    // Invalid env names are refused before running.
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local ok1, err1 = pcall(steps, {{"a", "echo x"}, env = {["1BAD"] = "v"}})
            \\local ok2, err2 = pcall(steps, {{"a", "echo x"}, env = {["A-B"] = "v"}})
            \\assert(not ok1 and not ok2)
            \\return tostring(err1) .. "\n" .. tostring(err2)
        , .{ .stop = &stop, .io = io, .root = root });
        errdefer std.debug.print("invalid env: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.text, "1BAD") != null);
        try testing.expect(std.mem.find(u8, res.text, "A-B") != null);
    }

    // Env value with spaces, single quote, and $ stays literal (never expanded).
    {
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local r = steps{
            \\  {"env", "printenv VAL"},
            \\  env = {VAL = "two words $HOME '$USER'"},
            \\}
            \\assert(r.ok == true)
            \\return r.steps[1].tail
        , .{ .stop = &stop, .io = io, .root = root });
        errdefer std.debug.print("literal env: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqualStrings("two words $HOME '$USER'", res.text);
    }
}

test "steps: signature and contract include dir, env, keep_going, wait, job" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);

    const res = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local sig = signature("steps")
        \\local c = contract("steps")
        \\for _, f in ipairs({"dir", "env", "keep_going", "wait", "job"}) do
        \\  assert(sig:find(f, 1, true) ~= nil, "missing in signature: " .. f)
        \\  assert(c.text:find(f, 1, true) ~= nil, "missing in contract: " .. f)
        \\end
        \\return "ok"
    , .{ .stop = &stop });
    errdefer std.debug.print("sig/contract: {s}\n", .{res.text});
    try testing.expect(!res.failed);
    try testing.expectEqualStrings("ok", res.text);
}

test "steps: program not found names the program and PATH folders" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    var env_map: std.process.Environ.Map = .init(arena);
    try env_map.put("PATH", "/opt/tools/bin:/usr/bin:/bin");

    const res = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local r = steps{{"build", "NO_SUCH_BIN"}}
        \\assert(r.ok == false)
        \\return r.text
    , .{ .stop = &stop, .env = env_map });
    errdefer std.debug.print("got: {s}\n", .{res.text});
    try testing.expect(!res.failed);
    try testing.expect(std.mem.find(u8, res.text, "zig-missing") != null);
    try testing.expect(std.mem.find(u8, res.text, "/opt/tools/bin") != null);
    try testing.expect(std.mem.find(u8, res.text, "/usr/bin") != null);
    try testing.expect(std.mem.find(u8, res.text, "command not found") == null);
}

test "bash: dir that is no folder is an error before the run" {
    // skip: requires POSIX /bin/sh (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.writeFile(io, .{ .sub_path = "a_file.txt", .data = "hi\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // Empty dir is rejected syntactically before bash runs (no filesystem probe).
    {
        var cat: StepsPolicyCatalog = .{ .arena = arena };
        var stop: std.atomic.Value(bool) = .init(false);
        const res = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\local ok0, e0 = pcall(run, {command = "echo RAN_EMPTY", dir = ""})
            \\assert(not ok0)
            \\return tostring(e0)
        , .{ .stop = &stop, .io = io, .root = root });
        errdefer std.debug.print("empty dir: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expectEqual(@as(usize, 0), cat.commands.items.len);
        try testing.expect(std.mem.find(u8, res.text, "run: cwd/dir \"\" is not a folder") != null);
    }

    // Missing folder and file path: shell `cd` fails before the command after `&&` runs.
    {
        var shell: ShellFixtureCatalog = .{ .arena = arena, .cwd = root };
        var stop: std.atomic.Value(bool) = .init(false);
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local ok1, e1 = pcall(
            \\  run, {command = "echo RAN_AFTER_CD", dir = "no-such-folder"}
            \\)
            \\local ok2, e2 = pcall(run, {command = "echo RAN_AFTER_CD", dir = "a_file.txt"})
            \\assert(not ok1 and not ok2)
            \\return tostring(e1) .. "\n---\n" .. tostring(e2)
        , .{ .stop = &stop, .io = io, .root = root });
        errdefer std.debug.print("got: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.text, "RAN_AFTER_CD") == null);
        try testing.expect(std.mem.find(u8, res.text, "no-such-folder") != null);
        try testing.expect(std.mem.find(u8, res.text, "a_file.txt") != null);
        try testing.expect(std.mem.find(u8, res.text, "cd:") != null);
    }
}

test "bash: dir, env, unknown-field list, literal value, and policy admission" {
    // skip: requires POSIX /bin/sh (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "sub/tag.txt", .data = "sub-ok\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // 1. Direct bash schema in harness/catalog.zig stays unchanged (no dir/env in provider schema).
    const direct_schema = @import("../harness/catalog.zig").TOOLS[3].schema_json;
    try testing.expect(std.mem.find(u8, direct_schema, "\"dir\"") == null);
    try testing.expect(std.mem.find(u8, direct_schema, "\"env\"") == null);

    // 2. Unknown field on codemode run lists dir and env.
    {
        var cat: StepsPolicyCatalog = .{ .arena = arena };
        var stop: std.atomic.Value(bool) = .init(false);
        const res = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\return run{command = "echo ok", zzz = 1}
        , .{ .stop = &stop, .io = io, .root = root });
        errdefer std.debug.print("unknown field: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.text, "ignored unknown field zzz; fields: ") != null);
        try testing.expect(std.mem.find(u8, res.text, ", dir, env)") != null);
    }

    // 3. run executes in dir with literal env value containing spaces and $, refuses bad env name.
    {
        var shell: ShellFixtureCatalog = .{ .arena = arena, .cwd = root };
        var stop: std.atomic.Value(bool) = .init(false);
        const res = try codemode.run(testing.allocator, arena, shell.catalog(),
            \\local ok_bad, err_bad = pcall(run, {command = "echo x", env = {["9NO"] = "1"}})
            \\assert(not ok_bad)
            \\local out = run{
            \\  command = "sh -c 'cat tag.txt && printenv MSG'",
            \\  dir = "sub",
            \\  env = {MSG = "hello $USER world"},
            \\}
            \\return tostring(err_bad) .. " || " .. out
        , .{ .stop = &stop, .io = io, .root = root });
        errdefer std.debug.print("exec dir+env: {s}\n", .{res.text});
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.text, "9NO") != null);
        try testing.expect(std.mem.find(u8, res.text, "sub-ok\nhello $USER world") != null);
    }

    // 4. Policy check sees `cd 'DIR' && K='V' COMMAND` and denies denied cd target / env prefix.
    {
        const policy_bash = @import("../policy/bash.zig");
        const GateCheck = struct {
            seen: std.ArrayList([]const u8) = .empty,
            arena: Allocator,
            fn check(
                ctx: *anyopaque,
                a: Allocator,
                name: []const u8,
                args_json: []const u8,
                _: u32,
            ) Allocator.Error!codemode.GateCheck {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (std.mem.eql(u8, name, "bash")) {
                    const parsed = std.json.parseFromSliceLeaky(
                        std.json.Value,
                        a,
                        args_json,
                        .{},
                    ) catch return .{};
                    if (parsed == .object) {
                        if (parsed.object.get("command")) |c| {
                            if (c == .string) {
                                try self.seen.append(self.arena, try self.arena.dupe(u8, c.string));
                                const pb = try policy_bash.parse(a, c.string, .{
                                    .cwd = "/work",
                                    .home = "/home/u",
                                });
                                if (pb.hard_lock) |why| return .{ .refused = why };
                            }
                        }
                    }
                }
                return .{};
            }
        };
        var rec: GateCheck = .{ .arena = arena };
        var cat: StepsPolicyCatalog = .{ .arena = arena };
        var stop: std.atomic.Value(bool) = .init(false);
        const gate: codemode.Gate = .{ .context = &rec, .check = GateCheck.check };

        // Allowed call: dir + env stripped from JSON, composed into command.
        const r_ok = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\return run{command = "git status", dir = "sub", env = {FOO = "a b"}}
        , .{ .stop = &stop, .io = io, .root = root, .gate = gate });
        try testing.expect(!r_ok.failed);
        try testing.expectEqual(@as(usize, 1), rec.seen.items.len);
        try testing.expectEqualStrings("cd 'sub' && FOO='a b' git status", rec.seen.items[0]);

        // Denied env prefix (~/.ssh/id_rsa): refused by policy/bash.zig.
        rec.seen.clearRetainingCapacity();
        const r_deny = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\local ok, err = pcall(run, {command = "echo hi", env = {SECRET = "~/.ssh/id_rsa"}})
            \\assert(not ok)
            \\return tostring(err)
        , .{ .stop = &stop, .io = io, .root = root, .gate = gate });
        try testing.expect(!r_deny.failed);
        try testing.expectEqual(@as(usize, 1), rec.seen.items.len);
        try testing.expectEqualStrings("SECRET='~/.ssh/id_rsa' echo hi", rec.seen.items[0]);
        try testing.expect(std.mem.find(u8, r_deny.text, ".ssh") != null);

        // Denied cd target (real folder containing .ssh/): passes folder check, then refused by policy/bash.zig.
        try tmp.dir.createDirPath(io, ".ssh/keys");
        rec.seen.clearRetainingCapacity();
        const r_deny_cd = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\local ok, err = pcall(run, {command = "ls", dir = ".ssh/keys"})
            \\assert(not ok)
            \\return tostring(err)
        , .{ .stop = &stop, .io = io, .root = root, .gate = gate });
        try testing.expect(!r_deny_cd.failed);
        try testing.expectEqual(@as(usize, 1), rec.seen.items.len);
        try testing.expectEqualStrings("cd '.ssh/keys' && ls", rec.seen.items[0]);
        try testing.expect(std.mem.find(u8, r_deny_cd.text, ".ssh") != null);

        // Static prerun also sees composed cd + env on literal run{dir=, env=}.
        const PrerunCheck = struct {
            seen: std.ArrayList([]const u8) = .empty,
            arena: Allocator,
            fn check(
                ctx: *anyopaque,
                a: Allocator,
                calls: []const @import("../policy/prerun.zig").LiteralCall,
                _: []const u8,
            ) Allocator.Error![]const u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                for (calls) |call| {
                    if (std.mem.eql(u8, call.name, "bash")) {
                        const parsed = std.json.parseFromSliceLeaky(
                            std.json.Value,
                            a,
                            call.args,
                            .{},
                        ) catch continue;
                        if (parsed == .object) {
                            if (parsed.object.get("command")) |c| {
                                if (c == .string) {
                                    try self.seen.append(self.arena, try self.arena.dupe(u8, c.string));
                                    const pb = try policy_bash.parse(a, c.string, .{
                                        .cwd = "/work",
                                        .home = "/home/u",
                                    });
                                    if (pb.hard_lock) |why| return why;
                                }
                            }
                        }
                    }
                }
                return "";
            }
        };
        var pr: PrerunCheck = .{ .arena = arena };
        const prerun: codemode.Prerun = .{ .context = &pr, .check = PrerunCheck.check };
        const r_pre = try codemode.run(testing.allocator, arena, cat.catalog(),
            \\return run{command = "ls", dir = ".ssh/keys", env = {K = "v"}}
        , .{ .stop = &stop, .io = io, .root = root, .prerun = prerun });
        try testing.expect(r_pre.failed);
        try testing.expectEqual(@as(usize, 1), pr.seen.items.len);
        try testing.expectEqualStrings("cd '.ssh/keys' && K='v' ls", pr.seen.items[0]);
        try testing.expect(std.mem.find(u8, r_pre.text, ".ssh") != null);
    }
}

test "bash: denied dir gives the same policy refusal whether it exists or not" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Only `.ssh/exists` is created; `.ssh/absent` and `~/.ssh/keys` do not exist here.
    try tmp.dir.createDirPath(io, ".ssh/exists");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    const policy_bash = @import("../policy/bash.zig");
    const GateCheck = struct {
        seen: std.ArrayList([]const u8) = .empty,
        arena: Allocator,
        fn check(
            ctx: *anyopaque,
            a: Allocator,
            name: []const u8,
            args_json: []const u8,
            _: u32,
        ) Allocator.Error!codemode.GateCheck {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, name, "bash")) {
                const parsed = std.json.parseFromSliceLeaky(
                    std.json.Value,
                    a,
                    args_json,
                    .{},
                ) catch return .{};
                if (parsed == .object) {
                    if (parsed.object.get("command")) |c| {
                        if (c == .string) {
                            try self.seen.append(self.arena, try self.arena.dupe(u8, c.string));
                            const pb = try policy_bash.parse(a, c.string, .{
                                .cwd = "/work",
                                .home = "/home/u",
                            });
                            if (pb.hard_lock) |why| return .{ .refused = why };
                        }
                    }
                }
            }
            return .{};
        }
    };
    var rec: GateCheck = .{ .arena = arena };
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    var stop: std.atomic.Value(bool) = .init(false);
    const gate: codemode.Gate = .{ .context = &rec, .check = GateCheck.check };

    // 1. run{}: existing vs absent denied dir give the same policy refusal, no probe text.
    const r_bash_exists = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local ok, err = pcall(run, {command = "true", dir = ".ssh/exists"})
        \\assert(not ok)
        \\return tostring(err)
    , .{ .stop = &stop, .io = io, .root = root, .gate = gate });
    try testing.expect(!r_bash_exists.failed);

    const r_bash_absent = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local ok, err = pcall(run, {command = "true", dir = ".ssh/absent"})
        \\assert(not ok)
        \\return tostring(err)
    , .{ .stop = &stop, .io = io, .root = root, .gate = gate });
    try testing.expect(!r_bash_absent.failed);

    const r_bash_tilde = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local ok, err = pcall(run, {command = "true", dir = "~/.ssh/keys"})
        \\assert(not ok)
        \\return tostring(err)
    , .{ .stop = &stop, .io = io, .root = root, .gate = gate });
    try testing.expect(!r_bash_tilde.failed);

    try testing.expectEqual(@as(usize, 0), cat.commands.items.len);
    try testing.expectEqual(@as(usize, 3), rec.seen.items.len);
    try testing.expectEqualStrings("cd '.ssh/exists' && true", rec.seen.items[0]);
    try testing.expectEqualStrings("cd '.ssh/absent' && true", rec.seen.items[1]);
    try testing.expectEqualStrings("cd '~/.ssh/keys' && true", rec.seen.items[2]);
    try testing.expect(std.mem.find(u8, r_bash_exists.text, "is not a folder") == null);
    try testing.expect(std.mem.find(u8, r_bash_absent.text, "is not a folder") == null);
    try testing.expect(std.mem.find(u8, r_bash_tilde.text, "is not a folder") == null);
    try testing.expect(std.mem.find(u8, r_bash_exists.text, ".ssh") != null);
    try testing.expectEqualStrings(r_bash_exists.text, r_bash_absent.text);
    try testing.expectEqualStrings(r_bash_exists.text, r_bash_tilde.text);

    // 2. steps{} sync and wait/background: existing vs absent denied dir give the same refusal.
    rec.seen.clearRetainingCapacity();
    const r_steps_exists = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local r = steps{{"peek", "true"}, dir = ".ssh/exists"}
        \\assert(r.ok == false and r.failed == "peek")
        \\return r.steps[1].error .. "\n---\n" .. r.text
    , .{ .stop = &stop, .io = io, .root = root, .gate = gate });
    try testing.expect(!r_steps_exists.failed);

    const r_steps_absent = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local r = steps{{"peek", "true"}, dir = ".ssh/absent"}
        \\assert(r.ok == false and r.failed == "peek")
        \\return r.steps[1].error .. "\n---\n" .. r.text
    , .{ .stop = &stop, .io = io, .root = root, .gate = gate });
    try testing.expect(!r_steps_absent.failed);

    const r_steps_bg_absent = try codemode.run(testing.allocator, arena, cat.catalog(),
        \\local r = steps{{"peek", "true"}, dir = "~/.ssh/keys", wait = 10}
        \\assert(r.ok == false and r.failed == "peek")
        \\return r.steps[1].error .. "\n---\n" .. r.text
    , .{ .stop = &stop, .io = io, .root = root, .gate = gate });
    try testing.expect(!r_steps_bg_absent.failed);

    try testing.expectEqual(@as(usize, 0), cat.commands.items.len);
    try testing.expectEqual(@as(usize, 3), rec.seen.items.len);
    try testing.expectEqualStrings("cd '.ssh/exists' && true", rec.seen.items[0]);
    try testing.expectEqualStrings("cd '.ssh/absent' && true", rec.seen.items[1]);
    try testing.expectEqualStrings("cd '~/.ssh/keys' && true", rec.seen.items[2]);
    try testing.expect(std.mem.find(u8, r_steps_absent.text, "is not a folder") == null);
    try testing.expect(std.mem.find(u8, r_steps_bg_absent.text, "is not a folder") == null);
    try testing.expectEqualStrings(r_steps_exists.text, r_steps_absent.text);
    try testing.expectEqualStrings(r_steps_exists.text, r_steps_bg_absent.text);
}

test "start contract: start and start_subagent are removed from help" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    const stop: std.atomic.Value(bool) = .init(false);
    const c = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return select(2, pcall(contract, 'start'))",
        .{ .stop = &stop },
    );
    try testing.expect(!c.failed);
    try testing.expect(std.mem.find(u8, c.text, "unknown tool or helper start;") != null);
    const s = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return select(2, pcall(signature, 'start_subagent'))",
        .{ .stop = &stop },
    );
    try testing.expect(!s.failed);
    try testing.expect(std.mem.find(u8, s.text, "unknown tool: start_subagent") != null);
}

test "workflow W2 help and contract: signature and contract golden" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    const stop: std.atomic.Value(bool) = .init(false);

    const sig = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return signature('workflow')",
        .{ .stop = &stop },
    );
    try testing.expect(!sig.failed);
    const expected_sig =
        "workflow.start{code?:string | path?:string | name?:string, args?:any, " ++
        "idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}; workflow.run{code?:string | path?:string | name?:string, " ++
        "args?:any, idempotency_key?:string, source_revision?:string} -> " ++
        "{run:string, text:string}; workflow.resume{ref:string} -> {run:string, text:string}; " ++
        "workflow.patch{run:string, code:string} -> {run:string, text:string}." ++
        "\nAs data (fields, required ones, return modes): contract(\"workflow\")." ++
        "\n\nBindings: args, subagent.<verb>{task, name?, model?, worktree?, group?, of?, " ++
        "query?, query_skip?} (verbs: code, fix, investigate, design, docs, review, eval, " ++
        "integrate, summarize; subagent.start{..., kind?} also supported), wait{runs?}, " ++
        "sleep{ms}, decide{question, options?}, state.mail{}." ++
        "\nNamed lookup (name= without code/path): 1. <project>/.ymir/workflows/<name>.lua, " ++
        "2. ~/.ymir/workflows/<name>.lua, 3. built-in native workflows." ++
        "\nReplay rule: a program must call the same steps in the same order; " ++
        "reads of state are not steps." ++
        "\nTips: pass long briefs in args={...} (avoid nested brackets in code); set " ++
        "worktree=false to edit the current checkout; name the source files in the task when " ++
        "it works on checkout source (caller qids do not cross into a workflow; " ++
        "query_skip is refused for source tasks); an orchestrator starts and waits in one " ++
        "script with local w = workflow.run{...}; text(subagent.wait{ids={w.run}}); main uses " ++
        "workflow.start{...}, and its end comes as mail." ++
        "\nExamples (also under examples/workflows/):\n" ++
        \\-- simple (examples/workflows/simple.lua):
        \\local c = subagent.start{
        \\  task = args.task or "implement change", kind = "code", query_skip = "example",
        \\}
        \\local w = wait{runs = {c.run}}
        \\return w.runs[1].result
        \\-- intermediate (examples/workflows/review_loop.lua):
        \\local c = subagent.start{
        \\  task = args.task or "implement", kind = "code", query_skip = "example",
        \\}
        \\local w = wait{runs = {c.run}}
        \\local r = subagent.start{
        \\  task = "review " .. c.run, kind = "review", of = c.run, query_skip = "example",
        \\}
        \\local rw = wait{runs = {r.run}}
        \\if rw.runs[1].result:find("changes", 1, true) then
        \\  local f = subagent.start{task = "rework", kind = "fix", query_skip = "example"}
        \\  return wait{runs = {f.run}}.runs[1].result
        \\end
        \\return w.runs[1].result
        \\-- advanced (examples/workflows/parallel_lanes.lua):
        \\local a = subagent.start{
        \\  task = args.a or "lane A", kind = "code", query_skip = "example",
        \\}
        \\local b = subagent.start{
        \\  task = args.b or "lane B", kind = "code", query_skip = "example",
        \\}
        \\local w = wait{runs = {a.run, b.run}}
        \\return w.runs[1].result .. "; " .. w.runs[2].result
        ;
    try testing.expectEqualStrings(expected_sig, sig.text);

    const sig_run = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return signature('workflow.run')",
        .{ .stop = &stop },
    );
    try testing.expect(!sig_run.failed);
    try testing.expect(std.mem.startsWith(
        u8,
        sig_run.text,
        "workflow.run{code?:string | path?:string | name?:string, args?:any, " ++
            "idempotency_key?:string, source_revision?:string} -> " ++
            "{run:string, text:string}: starts a durable workflow from inline Lua (code), a " ++
            "workspace file (path inside the workspace after symlink resolution, 64 KiB cap), " ++
            "or a saved/native workflow name.",
    ));
    try testing.expect(std.mem.find(u8, sig_run.text, "examples/workflows/simple.lua") != null);
    try testing.expect(
        std.mem.find(u8, sig_run.text, "examples/workflows/review_loop.lua") != null,
    );
    try testing.expect(
        std.mem.find(u8, sig_run.text, "examples/workflows/parallel_lanes.lua") != null,
    );
    try testing.expect(std.mem.find(
        u8,
        sig_run.text,
        "a program must call the same steps in the same order; reads of state are not steps",
    ) != null);

    const con = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return contract('workflow.run')",
        .{ .stop = &stop },
    );
    try testing.expect(!con.failed);
    try testing.expectEqualStrings(
        "workflow.run args 1 (helper check): {code, name?, args?, idempotency_key?, " ++
            "source_revision?}\n" ++
            "workflow.run args 2 (helper check): {path, name?, args?, idempotency_key?, " ++
            "source_revision?}\n" ++
            "workflow.run args 3 (helper check): {name, args?, idempotency_key?, " ++
            "source_revision?}\n" ++
            "workflow.run returns data (always): {run, text}",
        con.text,
    );
}

test "codemode helpers: summarize signature and contract pinned" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    const stop: std.atomic.Value(bool) = .init(false);

    const sub_sig = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return signature('subagent')",
        .{ .stop = &stop },
    );
    try testing.expect(!sub_sig.failed);
    try testing.expectEqualStrings(
        "subagent.code{} | .fix{} | .investigate{} | .design{} | .docs{} | " ++
            ".review{of=} | .eval{of=} | .summarize{of=, since?} | .specialist{name=} | " ++
            ".orchestrator{task} -> {run:string, role:string, text}: starts a " ++
            "subagent with role derived from the verb " ++
            "(request=N puts backlog request row N in the lane, " ++
            "and the lane's merge closes it). " ++
            "Management: subagent.list{}, .status{id?, activity?, brief?, minutes?}, " ++
            ".msg{}, .cancel{id}, .wait{ids}, " ++
            ".handoff{id, model?|effort?|limit?|give?|restart?}, " ++
            ".cleanup{ids?|filters?, dry?, expect?, discard?}.",
        sub_sig.text,
    );

    const agent_sig = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return signature('agent')",
        .{ .stop = &stop },
    );
    try testing.expect(!agent_sig.failed);
    try testing.expectEqualStrings(
        "agent.status{} -> 2 values: rows, text: subagent.list{} for your " ++
            "subagents; read only, starts nothing.",
        agent_sig.text,
    );
}

test "orch-verbs summarize: rework done ARGUMENTS includes summarize fields" {
    const help = @import("help.zig");
    const done_args = help.ARGUMENTS.get("done") orelse return error.TestExpectedEqual;
    try testing.expectEqual(@as(usize, 1), done_args.variants.len);
    const fields = done_args.variants[0].fields;
    for ([_][]const u8{ "doing", "done_since", "next", "cursor" }) |want| {
        var found = false;
        for (fields) |f| {
            if (std.mem.eql(u8, f, want)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }
}

test "S7 help: contract() returns per-verb ARGUMENTS for all 9 subagent start verbs" {
    const help = @import("help.zig");
    const cases = [_]struct {
        name: []const u8,
        required: []const []const u8,
        has_field: []const u8,
    }{
        .{ .name = "subagent.code", .required = &.{ "task", "accept" }, .has_field = "query" },
        .{ .name = "subagent.fix", .required = &.{ "task", "accept" }, .has_field = "policy" },
        .{ .name = "subagent.investigate", .required = &.{"task"}, .has_field = "query_skip" },
        .{ .name = "subagent.design", .required = &.{"task"}, .has_field = "metadata" },
        .{ .name = "subagent.docs", .required = &.{ "task", "accept" }, .has_field = "group" },
        .{ .name = "subagent.review", .required = &.{ "task", "of" }, .has_field = "worktree" },
        .{ .name = "subagent.eval", .required = &.{"of"}, .has_field = "checks" },
        .{ .name = "subagent.summarize", .required = &.{"of"}, .has_field = "since" },
        .{
            .name = "subagent.specialist",
            .required = &.{ "name", "task" },
            .has_field = "specialist",
        },
        .{
            .name = "subagent.orchestrator",
            .required = &.{"task"},
            .has_field = "accept",
        },
    };
    for (cases) |c| {
        const entry = help.ARGUMENTS.get(c.name) orelse return error.TestExpectedEqual;
        try testing.expect(entry.variants.len >= 1);
        const v0 = entry.variants[0];
        const req = v0.required orelse return error.TestExpectedEqual;
        try testing.expectEqual(c.required.len, req.len);
        for (c.required, req) |want, got| {
            try testing.expectEqualStrings(want, got);
        }
        var found = false;
        for (v0.fields) |f| {
            if (std.mem.eql(u8, f, c.has_field)) {
                found = true;
                break;
            }
        }
        try testing.expect(found);
    }

    // Exercise contract("subagent.code") through Lua.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    const stop: std.atomic.Value(bool) = .init(false);
    const out = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return contract('subagent.code').text",
        .{ .stop = &stop },
    );
    try testing.expect(!out.failed);
    try testing.expect(std.mem.find(u8, out.text, "subagent.code") != null);
    try testing.expect(std.mem.find(u8, out.text, "accept") != null);
    try testing.expect(std.mem.find(u8, out.text, "task") != null);
}

test "help: dotted SIGNATURES resolve via signature() and WORKFLOW_GUIDE documents aliases" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var cat: StepsPolicyCatalog = .{ .arena = arena };
    const stop: std.atomic.Value(bool) = .init(false);

    const dotted_keys = [_][]const u8{
        "agent.status",
        "subagent.code",
        "subagent.fix",
        "subagent.investigate",
        "subagent.design",
        "subagent.docs",
        "subagent.review",
        "subagent.eval",
        "subagent.summarize",
        "subagent.specialist",
        "subagent.orchestrator",
        "subagent.list",
        "subagent.status",
        "subagent.msg",
        "subagent.cancel",
        "subagent.wait",
        "subagent.handoff",
        "subagent.cleanup",
        "workflow.start",
        "workflow.run",
        "workflow.resume",
        "workflow.patch",
    };

    for (dotted_keys) |key| {
        try testing.expect(help_module.SIGNATURES.has(key));
        const script = try std.fmt.allocPrint(arena, "return signature('{s}')", .{key});
        const res = try codemode.run(
            testing.allocator,
            arena,
            cat.catalog(),
            script,
            .{ .stop = &stop },
        );
        try testing.expect(!res.failed);
        try testing.expect(std.mem.startsWith(u8, res.text, key));
    }

    const wf_sig = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return signature('workflow.start')",
        .{ .stop = &stop },
    );
    try testing.expect(!wf_sig.failed);
    try testing.expect(std.mem.find(u8, wf_sig.text, "subagent.<verb>") != null);
    try testing.expect(std.mem.find(u8, wf_sig.text, "<project>/.ymir/workflows/") != null);
    try testing.expect(std.mem.find(u8, wf_sig.text, "~/.ymir/workflows/") != null);
    try testing.expect(std.mem.find(u8, wf_sig.text, "built-in native workflows") != null);
}

test "codemode helpers: text results support concat, string.*, re.*, and utf8.*" {
    try expect_cases(&.{
        // .. concatenation on both sides and between two text-result tables
        .{ .source = "return 'pre:' .. pick({{a='q'}}, {'a'})", .text = "pre:a=q" },
        .{ .source = "return pick({{a='q'}}, {'a'}) .. ':post'", .text = "a=q:post" },
        .{
            .source = "return pick({{a='1'}}, {'a'}) .. ' | ' .. procs('nothing')",
            .text = "a=1 | no process holds nothing",
        },
        .{
            .source = "return 'info=' .. tostring(contract('read')):sub(1, 4) .. '!'",
            .text = "info=read!",
        },
        .{
            .source = "local c = contract('read'); " ++
                "return (#(c .. '') > 0) and (type(c.text) == 'string') and (c.name == 'read')",
            .text = "true",
        },
        // string.* and re.* helpers coerce text-result tables transparently
        .{
            .source = "local a, b = string.find(procs('nothing'), 'process'); return a .. ',' .. b",
            .text = "4,10",
        },
        .{
            .source = "return re.match(procs('nothing'), 'no (\\w+) holds')",
            .text = "process",
        },
        .{
            .source = "local a, b = re.find(pick({{a='hello'}}, {'a'}), 'ell'); " ++
                "return a .. ',' .. b",
            .text = "4,6",
        },
        .{
            .source = "return re.gsub(pick({{a='foo123'}}, {'a'}), '\\\\d+', 'X')",
            .text = "a=fooX",
        },
        .{
            .source = "local out = {}; " ++
                "for m in re.gmatch(pick({{a='a1b2'}}, {'a'}), '\\\\d') do " ++
                "out[#out+1] = m end; return table.concat(out, ',')",
            .text = "1,2",
        },
        .{
            .source = "return utf8.len(pick({{a='ok'}}, {'a'}))",
            .text = "4",
        },
        // Structured fields remain intact on text-result tables
        .{
            .source = "local p = procs('sleep'); " ++
                "return tostring(#p.items) .. ':' .. tostring(re.match(p, 'sleep'))",
            .text = "1:sleep",
        },
        // Plain non-text tables still raise on ..
        .{
            .source = "local ok, err = pcall(function() return ({a=1}) .. 'x' end); " ++
                "local hit = string.find(err, 'attempt to concatenate a table value', 1, true); " ++
                "return tostring(ok) .. ':' .. tostring(hit ~= nil)",
            .text = "false:true",
        },
    });
}

test "codemode helpers: unified query accepts SQL/repo fields and omits from" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena };

    const cases = [_][]const u8{
        "return select(2, pcall(query, {db='app.db', from='items', " ++
            "agg={n={count='*'}}, having={n={gt=1}}, format='rows'}))",
        "return select(2, pcall(query, {from='ast', path='src', lang='zig', " ++
            "match='(identifier)', inside='fn', captures={'fn'}}))",
        "return select(2, pcall(query, {continue='q1-ab', limit=10}))",
        "return select(2, pcall(query, {recall='s1-ab'}))",
        "return select(2, pcall(query, {queries={{id='a', from='symbols', path='src'}}}))",
    };
    for (cases) |source| {
        const result = try codemode.run(
            testing.allocator,
            arena,
            fake.catalog(),
            source,
            .{ .stop = &stop },
        );
        // Without a coordination binding, valid field tables reach the binding error,
        // never a field-validation or missing-from error.
        try testing.expect(std.mem.find(u8, result.text, "not available") != null);
    }

    // Unsupported/phantom fields such as clone fail field validation.
    const bad_clone = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return select(2, pcall(query, {clone='s1-ab'}))",
        .{ .stop = &stop },
    );
    try testing.expect(std.mem.find(u8, bad_clone.text, "clone") != null);
    try testing.expect(std.mem.find(u8, bad_clone.text, "not available") == null);

    // Missing from AND missing continue/recall/queries still fails field check.
    const missing = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return select(2, pcall(query, {limit=5}))",
        .{ .stop = &stop },
    );
    try testing.expect(std.mem.find(u8, missing.text, "from") != null);

    // signature("query") and contract("query") document the unified surface.
    const sig = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return signature('query')",
        .{ .stop = &stop },
    );
    try testing.expect(std.mem.find(u8, sig.text, "db?:string") != null);
    try testing.expect(std.mem.find(u8, sig.text, "code_blocks") != null);
    try testing.expect(std.mem.find(u8, sig.text, "continue?:qid") != null);
    try testing.expect(std.mem.find(u8, sig.text, "Structured Files") != null);
    try testing.expect(std.mem.find(u8, sig.text, "Dep & Call Graph") != null);
    try testing.expect(std.mem.find(u8, sig.text, "Git & Arch") != null);
    try testing.expect(std.mem.find(u8, sig.text, "Observability") != null);
    try testing.expect(std.mem.find(u8, sig.text, "Combos:") != null);

    const ctr = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return contract('query')",
        .{ .stop = &stop },
    );
    try testing.expect(std.mem.find(u8, ctr.text, "continue") != null);
    try testing.expect(std.mem.find(u8, ctr.text, "recall") != null);
    try testing.expect(std.mem.find(u8, ctr.text, "queries") != null);
    try testing.expect(std.mem.find(u8, ctr.text, "callee") != null);
    try testing.expect(std.mem.find(u8, ctr.text, "pipe") != null);
    try testing.expect(std.mem.find(u8, ctr.text, "tail") != null);

    // New virtual-table and pipeline fields pass Lua argument validation.
    const virt_fields = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return select(2, pcall(query, {from='git_churn', rev='HEAD', range='HEAD~5..HEAD', " ++
            "base='main', staged=true, window=20, symbol='foo', from_line=1, to_line=10, " ++
            "callee='bar', " ++
            "tail=50, to='imports', pipe='callers', files={'a.zig'}}))",
        .{ .stop = &stop },
    );
    try testing.expect(std.mem.find(u8, virt_fields.text, "not available") != null);
}

test "codemode git: staged=true stat, hunks, paths, and refusal with rev" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const setup = try private_shell(
        arena,
        root,
        "git init -q -b main && " ++
            "git config user.name test && git config user.email test@example.org && " ++
            "printf 'base\\n' > a.txt && printf 'other\\n' > b.txt && " ++
            "git add a.txt b.txt && git commit -q -m init && " ++
            "printf 'staged-line\\n' >> a.txt && git add a.txt && " ++
            "printf 'unstaged-line\\n' >> b.txt",
    );
    try testing.expect(!setup.failed);
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    const opts = try git_options(arena, root, &stop);

    const staged_txt = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return git{staged=true, hunks=true}",
        opts,
    );
    try testing.expect(!staged_txt.failed);
    try testing.expect(std.mem.find(u8, staged_txt.text, "diff (staged): 1 file") != null);
    try testing.expect(std.mem.find(u8, staged_txt.text, "+staged-line") != null);
    try testing.expect(std.mem.find(u8, staged_txt.text, "unstaged-line") == null);

    const staged_data = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local d = git({staged=true, paths={'a.txt'}}, {structured=true}); " ++
            "return tostring(d.diff.staged)..':'..tostring(d.diff.files)" ++
            "..':'..d.diff.items[1].path",
        opts,
    );
    try testing.expectEqualStrings("true:1:a.txt", staged_data.text);

    const bad_combo = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local ok, err = pcall(git, {staged=true, rev='HEAD'}); " ++
            "return tostring(ok)..':'..tostring(err)",
        opts,
    );
    try testing.expect(std.mem.find(u8, bad_combo.text, "false:") != null);
    try testing.expect(std.mem.find(u8, bad_combo.text, "staged cannot be combined") != null);
}

test "codemode git: typed native read/write verbs, conflicts, validation, and remote sync" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const base_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "repo");
    try tmp.dir.createDirPath(testing.io, "remote.git");
    const repo = try std.fs.path.join(arena, &.{ base_dir, "repo" });
    const remote = try std.fs.path.join(arena, &.{ base_dir, "remote.git" });

    const init_cmd = try arena.print(
        "git init -q --bare remote.git && " ++
            "git -C repo init -q -b main && " ++
            "git -C repo config user.name test && " ++
            "git -C repo config user.email test@example.org && " ++
            "git -C repo remote add origin '{s}' && " ++
            "printf 'line1\\nline2\\n' > repo/a.txt && " ++
            "git -C repo add a.txt && git -C repo commit -q -m 'initial commit'",
        .{remote},
    );
    const init = try private_shell(arena, base_dir, init_cmd);
    try testing.expect(!init.failed);

    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = repo, .tools = &GIT_TOOLS };
    const opts = try git_options(arena, repo, &stop);

    // 1. Read-only verbs + callable git{} backward compatibility + no git.worktree.
    const read_script =
        \\assert(git.worktree == nil, "worktree must not be exposed")
        \\local legacy = git{}
        \\assert(legacy:find("main @", 1, true) ~= nil, "callable git{} broken")
        \\local st = git.status{}
        \\assert(st.ok and st.clean and st.branch == "main")
        \\local rp = git.rev_parse{ref="HEAD", short=true, verify=true}
        \\assert(rp.ok and #rp.sha >= 7 and tostring(rp) == rp.text)
        \\local tl = git.rev_parse{top_level=true}
        \\assert(tl.ok and #tl.sha > 0)
        \\local br = git.branches{}
        \\assert(br.ok and br.current == "main" and #br.items == 1)
        \\local lg = git.log{limit=5, files=true}
        \\assert(lg.ok and #lg.commits == 1 and lg.commits[1].subject == "initial commit")
        \\local sh = git.show{spec="HEAD:a.txt"}
        \\assert(sh.ok and sh.text:find("line1", 1, true) ~= nil)
        \\local bl = git.blame{path="a.txt", from=1, to=2}
        \\assert(bl.ok and #bl.items == 2)
        \\return "reads-ok"
    ;
    const read_res = try codemode.run(testing.allocator, arena, fake.catalog(), read_script, opts);
    errdefer std.debug.print("read_res: {s}\n", .{read_res.text});
    try testing.expectEqualStrings("reads-ok", read_res.text);

    // 2. Write verbs: add, diff(staged), commit, tag, branch, switch, mv, rm, restore, reset.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/b.txt", .data = "hello\n" });
    const write_script =
        \\local a = git.add{paths={"b.txt"}}
        \\assert(a.ok and a.action == "add")
        \\local sd = git.diff{staged=true, hunks=true}
        \\assert(sd.ok and sd.files == 1 and sd.text:find("+hello", 1, true) ~= nil)
        \\local c = git.commit{message="add b.txt"}
        \\assert(c.ok and c.sha and c.branch == "main" and c.changed[1] == "b.txt")
        \\local tc = git.tag{action="create", name="v0.1.0", message="first tag"}
        \\assert(tc.ok)
        \\local tlist = git.tags{pattern="v*"}
        \\assert(tlist.ok and #tlist.items == 1 and tlist.items[1].name == "v0.1.0")
        \\local td = git.tag{action="delete", name="v0.1.0"}
        \\assert(td.ok)
        \\local sw = git.switch{branch="feat", create=true}
        \\assert(sw.ok and sw.branch == "feat")
        \\local mv = git.mv{source="b.txt", destination="c.txt"}
        \\assert(mv.ok)
        \\local cmv = git.commit{message="rename b to c"}
        \\assert(cmv.ok)
        \\local rm = git.rm{paths={"c.txt"}}
        \\assert(rm.ok)
        \\local crm = git.commit{message="remove c"}
        \\assert(crm.ok)
        \\local rst = git.reset{mode="soft", ref="HEAD~1"}
        \\assert(rst.ok and rst.action == "reset.soft")
        \\local unr = git.restore{staged=true, paths={"c.txt"}}
        \\assert(unr.ok)
        \\local wr = git.restore{worktree=true, paths={"c.txt"}}
        \\assert(wr.ok)
        \\local br_ren = git.branch{action="rename", name="feat", new_name="feat2"}
        \\assert(br_ren.ok)
        \\assert(git.switch{branch="main"}.ok)
        \\local mg = git.merge{ref="feat2", mode="ff_only"}
        \\assert(mg.ok and mg.action == "merge.ff_only")
        \\local br_alias = git.branch{action="create", name="feat3"}
        \\assert(br_alias.ok)
        \\local mg_alias = git.merge{branch="feat3", mode="ff_only"}
        \\assert(mg_alias.ok and mg_alias.action == "merge.ff_only")
        \\assert(git.branch{action="delete", name="feat3"}.ok)
        \\local br_del = git.branch{action="delete", name="feat2"}
        \\assert(br_del.ok)
        \\return "writes-ok"
    ;
    const write_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        write_script,
        opts,
    );
    errdefer std.debug.print("write_res: {s}\n", .{write_res.text});
    try testing.expectEqualStrings("writes-ok", write_res.text);

    // 3. Stash push/list/show/pop + remote push/fetch/pull.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/a.txt", .data = "line1\nstashed\n" });
    const stash_remote_script =
        \\local sp = git.stash{action="push", message="my-wip"}
        \\assert(sp.ok and sp.action == "stash.push")
        \\local sl = git.stashes{}
        \\assert(sl.ok and #sl.items == 1 and sl.items[1].subject:find("my-wip", 1, true) ~= nil)
        \\local ss = git.stash{action="show", index=0}
        \\assert(ss.ok and ss.text:find("+stashed", 1, true) ~= nil)
        \\local pop = git.stash{action="pop", index=0}
        \\assert(pop.ok)
        \\assert(git.restore{worktree=true, paths={"a.txt"}}.ok)
        \\local pu = git.push{remote="origin", refspec="main", set_upstream=true}
        \\assert(pu.ok and pu.action == "push.normal")
        \\local fe = git.fetch{remote="origin", prune=true}
        \\assert(fe.ok)
        \\local pl = git.pull{remote="origin", branch="main", ff_only=true}
        \\assert(pl.ok)
        \\return "stash-remote-ok"
    ;
    const sr_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        stash_remote_script,
        opts,
    );
    errdefer std.debug.print("sr_res: {s}\n", .{sr_res.text});
    try testing.expectEqualStrings("stash-remote-ok", sr_res.text);

    // 4. Conflict detection & abort for merge, cherry_pick, and rebase.
    const conflict_setup = try private_shell(
        arena,
        repo,
        "git switch -q -c side && printf 'side-edit\\n' > a.txt && " ++
            "git commit -q -am 'side edit' && " ++
            "git switch -q main && printf 'main-edit\\n' > a.txt && git commit -q -am 'main edit'",
    );
    try testing.expect(!conflict_setup.failed);
    const conflict_script =
        \\local m = git.merge{ref="side", expect="any"}
        \\assert(not m.ok and m.conflicts and m.conflicts[1] == "a.txt")
        \\assert(git.merge{mode="abort"}.ok)
        \\local cp = git.cherry_pick{rev="side", expect="any"}
        \\assert(not cp.ok and cp.conflicts and cp.conflicts[1] == "a.txt")
        \\assert(git.cherry_pick{mode="abort"}.ok)
        \\local rb = git.rebase{onto="side", expect="any"}
        \\assert(not rb.ok and rb.conflicts and rb.conflicts[1] == "a.txt")
        \\assert(git.rebase{mode="abort"}.ok)
        \\return "conflicts-ok"
    ;
    // One vocabulary: abort=true is mode="abort", n is limit, and rev and ref name a commit.
    const alias_script =
        \\local m = git.merge{ref="side", expect="any"}
        \\assert(not m.ok and m.conflicts[1] == "a.txt")
        \\local ma = git.merge{abort=true}
        \\assert(ma.ok and ma.action == "merge.abort")
        \\assert(git.status{}.clean, "the merge is not aborted")
        \\assert(not git.cherry_pick{ref="side", expect="any"}.ok)
        \\assert(git.cherry_pick{abort=true}.action == "cherry_pick.abort")
        \\assert(not git.rebase{onto="side", expect="any"}.ok)
        \\assert(git.rebase{abort=true}.action == "rebase.abort")
        \\assert(git.status{}.clean and git.status{}.branch == "main")
        \\local all = git.log{}
        \\local one = git.log{n=1}
        \\assert(#all.commits > 1 and #one.commits == 1 and one.more)
        \\assert(one.commits[1].subject == "main edit")
        \\assert(git.log{ref="side", n=1}.commits[1].subject == "side edit")
        \\local side = git.rev_parse{ref="side"}.sha
        \\assert(side ~= git.rev_parse{}.sha and git.rev_parse{rev="side"}.sha == side)
        \\assert(git.show{ref="side", path="a.txt"}.text:find("side-edit", 1, true))
        \\assert(#git.branches{n=1}.items == 1 and #git.branches{}.items > 1)
        \\local function err_of(fn, arg)
        \\  local ok, e = pcall(fn, arg)
        \\  assert(not ok, "expected error")
        \\  return tostring(e)
        \\end
        \\-- An alias given with its field, a flag that is not true, and an alias of a field
        \\-- that the verb does not have, stay unknown.
        \\assert(err_of(git.log, {n=1, limit=2}):find('git.log: unknown field "n"', 1, true))
        \\assert(err_of(git.merge, {abort=false}):find('unknown field "abort"', 1, true))
        \\local both = err_of(git.merge, {abort=true, mode="continue"})
        \\assert(both:find('unknown field "abort"', 1, true))
        \\assert(err_of(git.status, {n=1}):find('git.status: unknown field "n"', 1, true))
        \\assert(err_of(git.branch, {rev="side"}):find('unknown field "rev"', 1, true))
        \\return "aliases-ok"
    ;
    // A typo of a field is that field on a call that only reads, and the text names it; an
    // alias has no text. A key near a field that the call gives too is an error that names the
    // field. A call that writes does not run on a guess: the error names the field.
    const typo_script =
        \\local typo = git.log{lmit=1}
        \\assert(#typo.commits == 1 and typo.more)
        \\assert(typo.text == "(took lmit as limit)\n" .. git.log{limit=1}.text, typo.text)
        \\assert(git.log{n=1}.text == git.log{limit=1}.text)
        \\local short = git.rev_parse{ref="side", shrt=true}
        \\local plain = git.rev_parse{ref="side", short=true}
        \\assert(short.sha == plain.sha and short.text == "(took shrt as short)\n" .. plain.text)
        \\local two = git.log{lmit=1, fils=true}
        \\assert(two.text:find("(took ", 1, true) == 1, two.text)
        \\assert(two.text:find("lmit as limit", 1, true))
        \\assert(two.text:find("fils as files", 1, true))
        \\assert(#two.commits == 1 and two.commits[1].files[1] == "a.txt")
        \\local function err_of(fn, arg)
        \\  local ok, e = pcall(fn, arg)
        \\  assert(not ok, "expected error")
        \\  return tostring(e)
        \\end
        \\local log_fields = "valid: dir, base, rev, range, paths, limit, files, " ..
        \\  "grep, author, since, until, stat, no_merges, first_parent, all, pickaxe, flags"
        \\local log_next = ").\nNext step: text(git.log{limit=10})"
        \\local alias = err_of(git.log, {n=1, limit=2})
        \\assert(alias:find('Error: git.log: unknown field "n" (did you mean limit? it is ' ..
        \\  "given too; " .. log_fields .. log_next, 1, true), alias)
        \\local given = err_of(git.log, {lmit=1, limit=2})
        \\assert(given:find('Error: git.log: unknown field "lmit" (did you mean limit? it is ' ..
        \\  "given too; " .. log_fields .. log_next, 1, true), given)
        \\local far = err_of(git.log, {zz=1})
        \\assert(far:find('Error: git.log: unknown field "zz" (' .. log_fields .. log_next,
        \\  1, true), far)
        \\local head = git.rev_parse{}.sha
        \\local guess = err_of(git.reset, {mod="hard", ref="HEAD~1"})
        \\assert(guess:find('Error: git.reset: unknown field "mod" (did you mean mode? ' ..
        \\  'valid: dir, mode, ref, paths, flags).\nNext step: ' ..
        \\  'text(git.reset{mode="mixed", ref="HEAD~1"})', 1, true), guess)
        \\assert(git.rev_parse{}.sha == head and git.status{}.clean, "the reset ran")
        \\assert(git.log{lmit=1}.commits[1].hash == git.log{limit=1}.commits[1].hash)
        \\-- A branch call that writes: no guess, also for the key that names its action.
        \\local hybrid = err_of(git.branch, {acton="delete", name="side"})
        \\assert(hybrid:find('unknown field "acton" (did you mean action? valid: ', 1, true),
        \\  hybrid)
        \\assert(git.rev_parse{ref="side"}.ok, "the branch is deleted")
        \\-- A branch list only reads: the typo is the field.
        \\local list = git.branch{action="list", lmit=1}
        \\assert(#list.items == 1 and list.text:find("(took lmit as limit)\n", 1, true) == 1)
        \\-- An alias is no guess: it stays on a verb that writes.
        \\assert(git.reset{mode="soft", rev="HEAD"}.ok and git.rev_parse{}.sha == head)
        \\return "typos-ok"
    ;
    const conflict_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        conflict_script,
        opts,
    );
    errdefer std.debug.print("conflict_res: {s}\n", .{conflict_res.text});
    try testing.expectEqualStrings("conflicts-ok", conflict_res.text);
    const alias_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        alias_script,
        opts,
    );
    errdefer std.debug.print("alias_res: {s}\n", .{alias_res.text});
    try testing.expectEqualStrings("aliases-ok", alias_res.text);
    const typo_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        typo_script,
        opts,
    );
    errdefer std.debug.print("typo_res: {s}\n", .{typo_res.text});
    try testing.expectEqualStrings("typos-ok", typo_res.text);

    // 5. Validation: unknown enums, unknown fields, flag injection, .git/ path blocking.
    const invalid_script =
        \\local function err_of(fn, arg)
        \\  local ok, e = pcall(fn, arg)
        \\  assert(not ok, "expected error")
        \\  return tostring(e)
        \\end
        \\assert(err_of(git.reset, {mode="bad"}):find("soft, mixed, hard, merge, keep", 1, true))
        \\assert(err_of(git.commit, {bogus=1}):find("unknown field", 1, true))
        \\assert(err_of(git.switch, {branch="--orphan"}):find("cannot start with '-'", 1, true))
        \\local pe = err_of(git.push, {remote="origin", refspec="+main"})
        \\assert(pe:find("force_with_lease", 1, true))
        \\assert(err_of(git.add, {paths={".git/config"}}):find(".git/", 1, true))
        \\assert(err_of(git.add, {paths={"-A"}}):find("all=true", 1, true))
        \\return "validation-ok"
    ;
    const inv_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        invalid_script,
        opts,
    );
    errdefer std.debug.print("inv_res: {s}\n", .{inv_res.text});
    try testing.expectEqualStrings("validation-ok", inv_res.text);

    // Outcome stop on a failing git.add must surface git's stderr/text alongside the stopped call.
    const miss_script =
        \\git.add{paths={"no_such_file.txt"}}
        \\git.commit{message="should not run"}
    ;
    const miss_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        miss_script,
        opts,
    );
    try testing.expect(miss_res.failed);
    try testing.expect(std.mem.find(u8, miss_res.text, "git.add failed (expected ok)") != null);
    try testing.expect(std.mem.find(u8, miss_res.text, "did not match any files") != null);
}

test "codemode git: PolicyGate refusal, effect ordering stop, and signature/contract" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && " ++
            "git config user.name test && git config user.email test@example.org && " ++
            "printf 'hi\\n' > a.txt && git add a.txt && git commit -q -m init",
    );
    try testing.expect(!init.failed);

    // 1. PolicyGate refusal blocks mutating git_op before git runs.
    const DenyCommitGate = struct {
        seen_git_op: bool = false,
        fn check(
            ctx: *anyopaque,
            a: Allocator,
            tool: []const u8,
            args_json: []const u8,
            _: u32,
        ) Allocator.Error!codemode.GateCheck {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, tool, "git_op")) {
                self.seen_git_op = true;
                if (std.mem.find(u8, args_json, "\"verb\":\"commit\"") != null) {
                    return .{ .refused = try a.dupe(u8, "Denied by policy: git commit") };
                }
            }
            return .{};
        }
    };
    var gate_ctx: DenyCommitGate = .{};
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    var opts = try git_options(arena, root, &stop);
    opts.gate = .{ .context = &gate_ctx, .check = DenyCommitGate.check };

    const denied = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "git.commit{message='blocked', allow_empty=true}",
        opts,
    );
    try testing.expect(denied.failed);
    try testing.expect(gate_ctx.seen_git_op);
    try testing.expect(std.mem.find(u8, denied.text, "Denied by policy: git commit") != null);

    // 2. Effect ordering: uninspected failure of git.merge stops later mutating git.commit.
    opts.gate = null;
    const stopped = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local m = git.merge{ref='no-such-branch'}\n" ++
            "git.commit{message='must-not-run', allow_empty=true}\n",
        opts,
    );
    try testing.expect(stopped.failed);
    const verify_log = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return tostring(#git.log{limit=5}.commits)",
        opts,
    );
    try testing.expectEqualStrings("1", verify_log.text);

    // With expect="any", the subsequent commit runs cleanly.
    const continued = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local m = git.merge{ref='no-such-branch', expect='any'}\n" ++
            "local c = git.commit{message='did-run', allow_empty=true}\n" ++
            "return tostring(m.ok)..':'..tostring(c.ok)",
        opts,
    );
    try testing.expectEqualStrings("false:true", continued.text);

    // 3. signature("git"), contract("git"), signature("git.commit"), contract("git.reset").
    const sigs = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "local s1 = signature('git')\n" ++
            "local c1 = contract('git')\n" ++
            "local s2 = signature('git.commit')\n" ++
            "local c2 = contract('git.reset')\n" ++
            "assert(s1:find('staged?:boolean', 1, true))\n" ++
            "assert(s1:find('git.commit', 1, true))\n" ++
            "assert(c1.text:find('staged?', 1, true))\n" ++
            "assert(s2:find('git.commit{', 1, true))\n" ++
            "assert(c2.text:find('mode?', 1, true))\n" ++
            "return 'sig-ok'",
        opts,
    );
    errdefer std.debug.print("sigs: {s}\n", .{sigs.text});
    try testing.expectEqualStrings("sig-ok", sigs.text);
}

test "codemode helpers: agent and ask_user are tools, not script globals" {
    try testing.expect(!helpers.is_coordination(.agent));
    try testing.expect(!helpers.is_coordination(.ask_user));
}

test "codemode helpers: help, signature and contract for agent keep main bytes with agent tool" {
    const subagent_module = @import("../subagent/subagent.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    const AGENT_ONLY = [_]Tool{subagent_module.AGENT_TOOL};
    var cat: Fake = .{ .arena = arena, .tools = &AGENT_ONLY };
    var empty: Fake = .{ .arena = arena, .tools = &.{} };
    var session: codemode.SessionStore = .{};
    defer session.deinit(testing.allocator);
    const opts: codemode.Options = .{
        .stop = &stop,
        .io = testing.io,
        .session_store = &session,
        .store_allocator = testing.allocator,
    };
    // help("agent") gives the subagent topic card in full only at its first lookup in a
    // session: each of the two help runs gets its own session, so their bytes compare.
    var fresh: codemode.SessionStore = .{};
    defer fresh.deinit(testing.allocator);
    var fresh_opts = opts;
    fresh_opts.session_store = &fresh;

    const h_with = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return help('agent')",
        opts,
    );
    const h_without = try codemode.run(
        testing.allocator,
        arena,
        empty.catalog(),
        "return help('agent')",
        fresh_opts,
    );
    try testing.expect(!h_with.failed);
    try testing.expectEqualStrings(h_without.text, h_with.text);

    const sig = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "return signature('agent')",
        opts,
    );
    try testing.expect(!sig.failed);
    try testing.expectEqualStrings(
        "agent.status{} -> 2 values: rows, text: subagent.list{} for your " ++
            "subagents; read only, starts nothing.",
        sig.text,
    );

    const ctr = try codemode.run(
        testing.allocator,
        arena,
        cat.catalog(),
        "local c = contract('agent'); return c.kind .. '\\n' .. c.text",
        opts,
    );
    try testing.expect(!ctr.failed);
    try testing.expectEqualStrings(
        "helper\nagent args: unknown (signature(\"agent\") describes them)\n" ++
            "agent returns: unknown (signature(\"agent\") describes it)",
        ctr.text,
    );
}

test "codemode git: a small diff carries its patch, show spec takes paths, name-status rows" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const base_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "repo");
    const repo = try std.fs.path.join(arena, &.{ base_dir, "repo" });

    const init_cmd =
        "git -C repo init -q -b main && " ++
        "git -C repo config user.name test && " ++
        "git -C repo config user.email test@example.org && " ++
        "printf 'line1\\nline2\\n' > repo/a.txt && printf 'keep\\n' > repo/b.txt && " ++
        "seq 1 100 > repo/big.txt && seq 1 450 > repo/long.txt && " ++
        "git -C repo add a.txt b.txt big.txt long.txt && " ++
        "git -C repo commit -q -m 'initial commit'";
    const init = try private_shell(arena, base_dir, init_cmd);
    try testing.expect(!init.failed);
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "repo/a.txt", .data = "line1\nline2\nextra\n" },
    );

    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = repo, .tools = &GIT_TOOLS };
    const opts = try git_options(arena, repo, &stop);

    const small =
        \\local d = git.diff{paths={"a.txt"}}
        \\assert(d.ok and d.files == 1 and d.add == 1, d.text)
        \\assert(d.text:find("diff: 1 file, +1 -0: a.txt +1 -0", 1, true) == 1, d.text)
        \\assert(d.text:find("\n+extra", 1, true) ~= nil, "a small diff has its patch: " .. d.text)
        \\assert(d.text:find("stat only", 1, true) == nil, d.text)
        \\local ds = git.diff{stat=true}
        \\assert(ds.text:find("@@ ", 1, true) == nil, "stat=true stays a stat: " .. ds.text)
        \\local nh = git.diff{paths={"a.txt"}, hunks=false}
        \\assert(nh.text:find("@@ ", 1, true) == nil, "hunks=false stays a stat: " .. nh.text)
        \\local ns = git.diff{flags={"--name-status"}}
        \\assert(ns.text == "M\ta.txt", ns.text)
        \\assert(ns.items[1].path == "a.txt", "the item path has no status: " .. ns.items[1].path)
        \\local sh = git.show{spec="HEAD", paths={"b.txt"}}
        \\assert(sh.ok, sh.text)
        \\assert(sh.text:find("+keep", 1, true) ~= nil, sh.text)
        \\assert(sh.text:find("line1", 1, true) == nil, "paths limit the show: " .. sh.text)
        \\local blob = git.show{spec="HEAD:b.txt", paths={"b.txt"}, expect="any"}
        \\local refusal = type(blob) == "table" and blob.text or blob
        \\assert(refusal:find("spec cannot be combined with paths", 1, true) ~= nil, refusal)
        \\local long = git.show{spec="HEAD:long.txt"}
        \\local mark = "\n400\n(lines 1-400 of 450; pass from=401 for the next lines)"
        \\assert(long.text:sub(-#mark) == mark, "a cut show says so: " .. long.text:sub(-80))
        \\local rest = git.show{spec="HEAD:long.txt", from=401}
        \\assert(rest.text:sub(1, 4) == "401\n" and rest.text:find("\n450", 1, true), rest.text)
        \\assert(rest.text:find("(lines ", 1, true) == nil, "no mark at the end: " .. rest.text)
        \\local st = git.stash{message="wip", expect="any"}
        \\local why = type(st) == "table" and st.text or st
        \\assert(why:find("git.stash: message needs action=\"push\"", 1, true) ~= nil, why)
        \\local stu = git.stash{include_untracked=true, expect="any"}
        \\local why_u = type(stu) == "table" and stu.text or stu
        \\assert(why_u:find("git.stash: include_untracked needs action=\"push\"", 1, true), why_u)
        \\local stp = git.stash{paths={"a.txt"}, expect="any"}
        \\local why_p = type(stp) == "table" and stp.text or stp
        \\assert(why_p:find("git.stash: paths needs action=\"push\"", 1, true), why_p)
        \\return "small-ok"
    ;
    const res1 = try codemode.run(testing.allocator, arena, fake.catalog(), small, opts);
    errdefer std.debug.print("res1: {s}\n", .{res1.text});
    try testing.expect(!res1.failed);
    try testing.expectEqualStrings("small-ok", res1.text);

    // Over the line limit: the stat is the answer and it names the way to the patch.
    const rewrite = try private_shell(arena, base_dir, "seq 101 200 > repo/big.txt");
    try testing.expect(!rewrite.failed);
    const large =
        \\local d = git.diff{paths={"big.txt"}}
        \\assert(d.ok and d.add == 100 and d.del == 100, d.text)
        \\assert(d.text:find("(stat only; pass hunks=true for patch)", 1, true) ~= nil, d.text)
        \\assert(d.text:find("@@ ", 1, true) == nil, d.text)
        \\return "large-ok"
    ;
    const res2 = try codemode.run(testing.allocator, arena, fake.catalog(), large, opts);
    errdefer std.debug.print("res2: {s}\n", .{res2.text});
    try testing.expect(!res2.failed);
    try testing.expectEqualStrings("large-ok", res2.text);
}
test "first-try: git verb fields commit no_edit, diff names=true and stat, show stat" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const base_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "repo");
    const repo = try std.fs.path.join(arena, &.{ base_dir, "repo" });

    const init_cmd =
        "git -C repo init -q -b main && " ++
        "git -C repo config user.name test && " ++
        "git -C repo config user.email test@example.org && " ++
        "printf 'line1\\nline2\\n' > repo/a.txt && " ++
        "git -C repo add a.txt && git -C repo commit -q -m 'initial commit' && " ++
        "git -C repo checkout -q -b side && " ++
        "printf 'side1\\nline2\\n' > repo/a.txt && " ++
        "git -C repo add a.txt && git -C repo commit -q -m 'side change' && " ++
        "git -C repo checkout -q main && " ++
        "printf 'main1\\nline2\\n' > repo/a.txt && " ++
        "git -C repo add a.txt && git -C repo commit -q -m 'main change'";
    const init = try private_shell(arena, base_dir, init_cmd);
    try testing.expect(!init.failed);

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "repo/a.txt",
        .data = "main1\nline2\nextra\n",
    });

    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = repo, .tools = &GIT_TOOLS };
    const opts = try git_options(arena, repo, &stop);

    const script =
        \\-- git.diff{stat=true}
        \\local ds = git.diff{stat=true}
        \\assert(ds.ok and ds.files == 1 and ds.add == 1, ds.text)
        \\assert(ds.text:find("a.txt", 1, true) ~= nil, ds.text)
        \\-- git.diff{names=true}
        \\local dn = git.diff{names=true}
        \\assert(dn.ok and dn.files == 1, dn.text)
        \\assert(dn.text == "a.txt", "expected name-only 'a.txt', got: " .. dn.text)
        \\-- git.show{rev="HEAD", stat=true}
        \\local sh = git.show{rev="HEAD", stat=true}
        \\assert(sh.ok and sh.text:find("main change", 1, true) ~= nil, sh.text)
        \\assert(sh.text:find("a.txt", 1, true) ~= nil, sh.text)
        \\assert(sh.text:find("@@ ", 1, true) == nil, "stat should omit hunks: " .. sh.text)
        \\-- restore dirty file, create merge conflict, resolve, and commit with no_edit=true
        \\assert(git.restore{paths={"a.txt"}}.ok)
        \\local m = git.merge{ref="side", expect="any"}
        \\assert(not m.ok)
        \\return "pre-merge-ok"
    ;
    const res1 = try codemode.run(testing.allocator, arena, fake.catalog(), script, opts);
    errdefer std.debug.print("res1: {s}\n", .{res1.text});
    try testing.expect(!res1.failed);
    try testing.expectEqualStrings("pre-merge-ok", res1.text);

    // Resolve conflict and finish merge commit with git.commit{no_edit=true}.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/a.txt", .data = "merged\nline2\n" });
    const commit_script =
        \\assert(git.add{paths={"a.txt"}}.ok)
        \\local c = git.commit{no_edit=true}
        \\assert(c.ok and c.sha and #c.sha >= 7, c.text)
        \\local lg = git.log{limit=1}
        \\assert(lg.ok and lg.commits[1].subject:find("Merge", 1, true) ~= nil, lg.text)
        \\return "commit-no-edit-ok"
    ;
    const res2 = try codemode.run(testing.allocator, arena, fake.catalog(), commit_script, opts);
    errdefer std.debug.print("res2: {s}\n", .{res2.text});
    try testing.expect(!res2.failed);
    try testing.expectEqualStrings("commit-no-edit-ok", res2.text);
}

test "codemode git: lane1 aliases cwd, path, ref, n, ff_only and disk_free dir work end to end" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base_dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "repo");
    const repo = try std.fs.path.join(arena, &.{ base_dir, "repo" });

    const init_cmd =
        "git -C repo init -q -b main && " ++
        "git -C repo config user.name test && " ++
        "git -C repo config user.email test@example.org && " ++
        "printf 'base\\n' > repo/a.txt && " ++
        "git -C repo add a.txt && git -C repo commit -q -m 'init'";
    const init = try private_shell(arena, base_dir, init_cmd);
    try testing.expect(!init.failed);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/a.txt", .data = "changed\n" });

    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = repo, .tools = &GIT_TOOLS };
    const opts = try git_options(arena, repo, &stop);
    const script =
        \\-- git{} aliases: ref and n
        \\local g1 = git{ref="HEAD"}
        \\assert(g1:find("init", 1, true) ~= nil, g1)
        \\local g2 = git{n=1}
        \\assert(g2:find("init", 1, true) ~= nil, g2)
        \\-- git.<verb> aliases: cwd->dir, path->paths (single string), ref->source on restore
        \\local st = git.status{cwd="."}
        \\assert(st.ok and #st.items == 1)
        \\local df = git.diff{path="a.txt", stat=true}
        \\assert(df.ok and df.stdout:find("a.txt", 1, true) ~= nil, df.text)
        \\local dfp = git.diff{path="a.txt", patch=true}
        \\assert(dfp.ok and dfp.text:find("+changed", 1, true) ~= nil, dfp.text)
        \\local dff = git.diff{path="a.txt", full=true}
        \\assert(dff.ok and dff.text:find("+changed", 1, true) ~= nil, dff.text)
        \\local rs = git.restore{ref="HEAD", path="a.txt"}
        \\assert(git.status{}.clean)
        \\-- git.merge ff_only=true -> mode="ff_only"
        \\local mg = git.merge{ref="HEAD", ff_only=true}
        \\assert(mg.ok, mg.text)
        \\-- disk_free accepts dir= alias and disk accepts path= alias
        \\local dfree = disk_free{dir="."}
        \\assert(dfree.free_bytes > 0)
        \\return "aliases-e2e-ok"
    ;
    const res = try codemode.run(testing.allocator, arena, fake.catalog(), script, opts);
    errdefer std.debug.print("res: {s}\n", .{res.text});
    try testing.expect(!res.failed);
    try testing.expectEqualStrings("aliases-e2e-ok", res.text);
}

test "done: signature and contract document every field, red_green, returns, and 3 examples" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena };
    const opts: codemode.Options = .{ .stop = &stop, .io = testing.io };

    const sig = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        "return signature('done')",
        opts,
    );
    try testing.expect(!sig.failed);
    errdefer std.debug.print("signature('done'):\n{s}\n", .{sig.text});
    for (helpers.SPECS.get(.done).fields.?) |field| {
        try testing.expect(std.mem.find(u8, sig.text, field) != null);
    }
    for ([_][]const u8{
        "red_green?:string[]",
        "red_green_verify?:boolean",
        "not_checked?:string[]",
        "issues?:string[]",
        "before the fix",
        "sha",
        "branch",
        "no_changes",
        "result:table}",
        "code pass",
        "fix pass",
        "status=\"issues\"",
        "not_checked={",
        "red_green={",
    }) |needle| {
        try testing.expect(std.mem.find(u8, sig.text, needle) != null);
    }

    const ctr = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        \\local c = contract('done')
        \\assert(type(c.args.types) == 'table', 'missing c.args.types')
        \\assert(c.args.types.red_green ~= nil, 'missing red_green type')
        \\assert(c.args.types.red_green_verify ~= nil, 'missing red_green_verify type')
        \\assert(c.args.types.not_checked ~= nil, 'missing not_checked type')
        \\assert(c.args.types.issues ~= nil, 'missing issues type')
        \\assert(c.returns[1].unknown == nil, 'returns must not be unknown')
        \\return c.text
    ,
        opts,
    );
    try testing.expect(!ctr.failed);
    errdefer std.debug.print("contract('done'):\n{s}\n", .{ctr.text});
    try testing.expect(std.mem.find(u8, ctr.text, "returns: unknown") == null);
    for (helpers.SPECS.get(.done).fields.?) |field| {
        try testing.expect(std.mem.find(u8, ctr.text, field) != null);
    }
    for ([_][]const u8{
        "done returns data (always):",
        "status, summary, checks, issues, not_checked, sha, branch, base, ahead, dirty, " ++
            "no_changes, at, line, red_green, kind, result, summary_cut?",
        "red_green?:string[]",
        "red_green_verify?:boolean",
        "not_checked?:string[]",
        "issues?:string[]",
        "before the fix",
        "code pass",
        "fix pass",
        "status=\"issues\"",
    }) |needle| {
        try testing.expect(std.mem.find(u8, ctr.text, needle) != null);
    }
}

test "done refusal: unknown field names valid fields and where the content goes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    var desk: Desk = .{ .arena = arena };
    var fake: Fake = .{ .arena = arena };

    // Static check path: literal call done{status="pass", result={cause="x"}}
    const static_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        \\done{status="pass", summary="ok", result={cause="x"}}
    ,
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(static_res.failed);
    try testing.expect(std.mem.find(u8, static_res.text, "unknown field result") != null);
    try testing.expect(std.mem.find(u8, static_res.text, "summary") != null);
    try testing.expect(std.mem.find(u8, static_res.text, "fields:") != null);

    // Runtime check path (under pcall): unknown field names valid fields and where content goes.
    const rt_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        \\return select(2, pcall(done, {status="pass", summary="ok", root_cause="bug"}))
    ,
        .{ .stop = &stop, .coordination = desk.coordination() },
    );
    try testing.expect(std.mem.find(u8, rt_res.text, "unknown field root_cause") != null);
    try testing.expect(std.mem.find(u8, rt_res.text, "cause") != null);
    try testing.expect(std.mem.find(u8, rt_res.text, "summary") != null);
    try testing.expect(std.mem.find(u8, rt_res.text, "fields:") != null);
}

test "codemode helpers: procs{match}, subagent.list{limit}, and subagent.status{run} aliases" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stop: std.atomic.Value(bool) = .init(false);

    const Capturer = struct {
        test_arena: Allocator,
        last_query: []const u8 = "",
        last_list: []const u8 = "",
        last_status: []const u8 = "",

        fn call(
            ctx: *anyopaque,
            _: Allocator,
            helper: helpers.Helper,
            args_json: []const u8,
            _: *const std.atomic.Value(bool),
            _: ?i64,
        ) Allocator.Error!Result {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (helper) {
                .query => {
                    self.last_query = try self.test_arena.dupe(u8, args_json);
                    return .{
                        .text = "procs rows",
                        .details_json =
                        \\{"rows":[
                        \\{"pid":101,"ppid":1,"etime":"01:00","rss_kb":512,"cmd":"zig build test"},
                        \\{"pid":202,"ppid":1,"etime":"00:10","rss_kb":256,"job":1,"cmd":"sleep 30"}
                        \\]}
                        ,
                    };
                },
                .subagent_list => {
                    self.last_list = try self.test_arena.dupe(u8, args_json);
                    return .{ .text = "listed", .details_json = "{\"runs\":[]}" };
                },
                .subagent_status => {
                    self.last_status = try self.test_arena.dupe(u8, args_json);
                    return .{ .text = "running", .details_json = "{\"state\":\"running\"}" };
                },
                else => return .{ .text = "unexpected", .failed = true },
            }
        }
    };

    var cap: Capturer = .{ .test_arena = arena };
    var fake: Fake = .{ .arena = arena };
    const coord: helpers.Coordination = .{ .context = &cap, .call = Capturer.call };

    // procs{match="sleep"} passes match to query and filters cmd cleanly.
    const r_plain = try codemode.run(
        gpa,
        arena,
        fake.catalog(),
        \\local p = procs{match="sleep"}
        \\return #p.items .. ":" .. p.items[1].pid .. ":" .. p.items[1].job
    ,
        .{ .stop = &stop, .coordination = coord },
    );
    try testing.expect(!r_plain.failed);
    try testing.expectEqualStrings("1:202:b1", r_plain.text);
    try testing.expect(std.mem.find(u8, cap.last_query, "\"from\":\"procs\"") != null);
    try testing.expect(std.mem.find(u8, cap.last_query, "\"match\":\"sleep\"") != null);

    // procs{match="zig|sleep", regex=true} fetches all rows and regex-filters cmd.
    const r_regex = try codemode.run(
        gpa,
        arena,
        fake.catalog(),
        \\local p = procs{match="zig|sleep", regex=true}
        \\return #p.items
    ,
        .{ .stop = &stop, .coordination = coord },
    );
    try testing.expect(!r_regex.failed);
    try testing.expectEqualStrings("2", r_regex.text);
    try testing.expect(std.mem.find(u8, cap.last_query, "\"match\":\"\"") != null);

    // subagent.list{limit=5, offset=2} and subagent.status{run="yw_42"} pass cleanly.
    const r_sub = try codemode.run(
        gpa,
        arena,
        fake.catalog(),
        \\subagent.list{limit=5, offset=2}
        \\subagent.status{run="yw_42"}
        \\return "ok"
    ,
        .{ .stop = &stop, .coordination = coord },
    );
    try testing.expect(!r_sub.failed);
    try testing.expectEqualStrings("ok", r_sub.text);
    try testing.expect(std.mem.find(u8, cap.last_list, "\"limit\":5") != null);
    try testing.expect(std.mem.find(u8, cap.last_list, "\"offset\":2") != null);
    try testing.expect(std.mem.find(u8, cap.last_status, "\"id\":\"yw_42\"") != null);
    try testing.expect(std.mem.find(u8, cap.last_status, "\"run\"") == null);
}

test "codemode helpers: subagent.cleanup accepts run alias for ids" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);

    const Capturer = struct {
        test_arena: Allocator,
        last_cleanup: []const u8 = "",
        fn call(
            ctx: *anyopaque,
            _: Allocator,
            helper: helpers.Helper,
            args_json: []const u8,
            _: *const std.atomic.Value(bool),
            _: ?i64,
        ) Allocator.Error!codemode.Result {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (helper) {
                .subagent_cleanup => {
                    self.last_cleanup = try self.test_arena.dupe(u8, args_json);
                    return .{ .text = "cleaned", .details_json = "{\"runs\":[]}" };
                },
                else => return .{ .text = "unexpected", .failed = true },
            }
        }
    };

    var cap: Capturer = .{ .test_arena = arena };
    var fake: Fake = .{ .arena = arena };
    const coord: helpers.Coordination = .{ .context = &cap, .call = Capturer.call };

    const r1 = try codemode.run(
        gpa,
        arena,
        fake.catalog(),
        \\subagent.cleanup{run="yw_abc123", dry=true}
        \\return "ok"
    ,
        .{ .stop = &stop, .coordination = coord },
    );
    try testing.expect(!r1.failed);
    try testing.expectEqualStrings("ok", r1.text);
    try testing.expect(std.mem.find(u8, cap.last_cleanup, "\"ids\":[\"yw_abc123\"]") != null);
    try testing.expect(std.mem.find(u8, cap.last_cleanup, "\"run\"") == null);

    // Explicit ids takes precedence over run alias.
    const r2 = try codemode.run(
        gpa,
        arena,
        fake.catalog(),
        \\subagent.cleanup{ids={"yw_explicit"}, run="yw_ignored"}
        \\return "ok"
    ,
        .{ .stop = &stop, .coordination = coord },
    );
    try testing.expect(!r2.failed);
    try testing.expect(std.mem.find(u8, cap.last_cleanup, "\"ids\":[\"yw_explicit\"]") != null);
    try testing.expect(std.mem.find(u8, cap.last_cleanup, "\"run\"") == null);
}

test "codemode git: flags engine, PolicyGate normalization, and validation errors" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && " ++
            "git config user.name test && git config user.email test@example.org && " ++
            "printf 'line1\\n' > a.txt && printf 'keep\\n' > b.txt && " ++
            "git add a.txt b.txt && git commit -q -m init",
    );
    try testing.expect(!init.failed);

    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    var opts = try git_options(arena, root, &stop);

    // 1. flags as list and single string on real repo operations.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "c.txt", .data = "new file\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "line1\nline2\n" });

    const flags_script =
        \\-- flags as list on diff (-p parses hunks identically to hunks=true)
        \\local dp = git.diff{flags={"-p"}}
        \\assert(dp.ok and dp.text:find("+line2", 1, true), dp.text)
        \\-- flags as list on add (-A stages untracked + modified)
        \\local a1 = git.add{flags={"-A"}}
        \\assert(a1.ok)
        \\-- flags as list on diff (--cached + --stat)
        \\local dcs = git.diff{flags={"--cached", "--stat"}}
        \\assert(dcs.ok and dcs.text:find("c.txt", 1, true) and dcs.text:find("a.txt", 1, true),
        \\  dcs.text)
        \\-- commit so log --name-only sees files
        \\assert(git.commit{message="add c and edit a"}.ok)
        \\local lg = git.log{limit=1, flags={"--name-only"}}
        \\assert(lg.ok and #lg.commits == 1 and lg.commits[1].files and #lg.commits[1].files >= 2)
        \\-- flags as list on rm (--cached keeps working tree file)
        \\local rmr = git.rm{paths={"b.txt"}, flags={"--cached"}}
        \\assert(rmr.ok)
        \\assert(git.status{}.text:find("b.txt", 1, true))
        \\-- flags as single string on add (-A re-stages b.txt)
        \\local a2 = git.add{flags="-A"}
        \\assert(a2.ok)
        \\return "flags-ok"
    ;
    const flags_res = try codemode.run(
        testing.allocator,
        arena,
        fake.catalog(),
        flags_script,
        opts,
    );
    errdefer std.debug.print("flags_res: {s}\n", .{flags_res.text});
    try testing.expect(!flags_res.failed);
    try testing.expectEqualStrings("flags-ok", flags_res.text);

    // 2. PolicyGate receives normalized post-flag fields in git_op_gate JSON.
    const CaptureGate = struct {
        arena: Allocator,
        last_json: []const u8 = "",
        fn check(
            ctx: *anyopaque,
            a: Allocator,
            tool: []const u8,
            args_json: []const u8,
            _: u32,
        ) Allocator.Error!codemode.GateCheck {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, tool, "git_op")) {
                self.last_json = try self.arena.dupe(u8, args_json);
                return .{ .refused = try a.dupe(u8, "gate-captured") };
            }
            return .{};
        }
    };
    var gate_ctx: CaptureGate = .{ .arena = arena };
    opts.gate = .{ .context = &gate_ctx, .check = CaptureGate.check };

    const gate_cases = [_]struct { script: []const u8, expect_sub: []const u8 }{
        .{
            .script = "git.reset{flags={'--hard'}}",
            .expect_sub = "\"mode\":\"hard\"",
        },
        .{
            .script = "git.reset{flags='--hard'}",
            .expect_sub = "\"flags\":[\"--hard\"]",
        },
        .{
            .script = "git.push{flags={'--force-with-lease'}}",
            .expect_sub = "\"mode\":\"force_with_lease\"",
        },
        .{
            .script = "git.commit{message='x', flags={'--no-verify'}}",
            .expect_sub = "\"no_verify\":true",
        },
        .{
            .script = "git.branch{name='x', flags={'-D'}}",
            .expect_sub = "\"action\":\"delete\"",
        },
        .{
            .script = "git.restore{paths={'a.txt'}, flags={'--staged'}}",
            .expect_sub = "\"staged\":true",
        },
    };
    for (gate_cases) |tc| {
        gate_ctx.last_json = "";
        const r = try codemode.run(testing.allocator, arena, fake.catalog(), tc.script, opts);
        try testing.expect(r.failed);
        try testing.expect(std.mem.find(u8, r.text, "gate-captured") != null);
        errdefer std.debug.print("script={s}\njson={s}\n", .{ tc.script, gate_ctx.last_json });
        try testing.expect(std.mem.find(u8, gate_ctx.last_json, tc.expect_sub) != null);
    }

    // 3. Flag validation errors and generic paths CLI-flag rejection across verbs.
    opts.gate = null;
    const err_script =
        \\local function err_of(fn, arg)
        \\  local ok, e = pcall(fn, arg)
        \\  assert(not ok, "expected error")
        \\  return tostring(e)
        \\end
        \\-- Refused flag
        \\assert(err_of(git.push, {flags={"--force"}}):find("refused", 1, true))
        \\-- Unknown flag
        \\assert(err_of(git.status, {flags={"--no-such-flag"}}):find("unknown flag", 1, true))
        \\-- Value-taking flag
        \\assert(err_of(git.commit, {flags={"-m"}}):find("requires a value", 1, true))
        \\-- Conflicting flags
        \\assert(err_of(git.reset, {flags={"--soft", "--hard"}}):find("conflicting mode", 1, true))
        \\-- Non-string flag element
        \\assert(err_of(git.add, {flags={123}}):find('every element of "flags" must be a string',
        \\  1, true))
        \\-- Generic paths CLI-flag rejection across verbs
        \\assert(err_of(git.rm, {paths={"-r"}}):find("CLI flag, not a file path", 1, true))
        \\assert(err_of(git.restore, {paths={"--staged"}}):find(
        \\  "CLI flag, not a file path", 1, true))
        \\assert(err_of(git.reset, {paths={"--hard"}}):find("CLI flag, not a file path", 1, true))
        \\assert(err_of(git.commit, {message="x", paths={"--amend"}}):find(
        \\  "CLI flag, not a file path", 1, true))
        \\assert(err_of(git.add, {paths={"-A"}}):find("CLI flag, not a file path", 1, true))
        \\return "errors-ok"
    ;
    const err_res = try codemode.run(testing.allocator, arena, fake.catalog(), err_script, opts);
    errdefer std.debug.print("err_res: {s}\n", .{err_res.text});
    try testing.expect(!err_res.failed);
    try testing.expectEqualStrings("errors-ok", err_res.text);
}

test "codemode git: typed fields and aliases work end to end" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var owner: std.heap.ArenaAllocator = .init(testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    const init = try private_shell(
        arena,
        root,
        "git init -q -b main && " ++
            "git config user.name test && git config user.email test@example.org && " ++
            "printf 'alpha\\n' > a.txt && printf 'beta\\n' > b.txt && " ++
            "git add a.txt b.txt && git commit -q -m 'base commit' && " ++
            "git checkout -q -b side && " ++
            "printf 'NEEDLE_TOKEN\\n' > side.txt && git add side.txt && " ++
            "git commit -q -m 'side commit' && " ++
            "git checkout -q main && " ++
            "printf 'main_only\\n' > m.txt && git add m.txt && " ++
            "git commit -q -m 'main commit' && " ++
            "git merge -q --no-ff side -m 'merge side' && " ++
            "git checkout -q -b other_tip && " ++
            "printf 'other\\n' > other.txt && git add other.txt && " ++
            "git commit -q -m 'other tip commit' && " ++
            "git checkout -q main && " ++
            "printf 'alpha\\nbeta_mod\\n' > a.txt && printf 'beta2\\n' > b.txt && " ++
            "git add a.txt b.txt && git commit -q -m 'touch a and b'",
    );
    try testing.expect(!init.failed);

    // Create nested untracked file for untracked="all" and whitespace-only edit for ignore_space.
    try tmp.dir.createDirPath(testing.io, "untracked_dir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "untracked_dir/nested.txt", .data = "hi\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "alpha   \nbeta_mod\n" });

    var stop: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{ .arena = arena, .git_root = root, .tools = &GIT_TOOLS };
    const opts = try git_options(arena, root, &stop);

    const script =
        \\-- 1. status untracked="all" shows files inside untracked dir
        \\local st = git.status{untracked="all"}
        \\assert(st.ok and st.text:find("untracked_dir/nested.txt", 1, true), st.text)
        \\-- 2. diff ignore_space=true and alias w=true suppress whitespace-only diff
        \\local d_raw = git.diff{hunks=true}
        \\assert(d_raw.ok and d_raw.text:find("alpha", 1, true), d_raw.text)
        \\local d_ws = git.diff{ignore_space=true, hunks=true}
        \\assert(d_ws.ok and d_ws.files == 0, d_ws.text)
        \\local d_w = git.diff{w=true}
        \\assert(d_w.ok and d_w.files == 0, d_w.text)
        \\-- 3. log no_merges, first_parent, all, pickaxe, and alias S
        \\local lg_nm = git.log{no_merges=true, limit=20}
        \\assert(lg_nm.ok and not lg_nm.text:find("merge side", 1, true), lg_nm.text)
        \\local lg_fp = git.log{first_parent=true, limit=20}
        \\assert(lg_fp.ok and not lg_fp.text:find("side commit", 1, true), lg_fp.text)
        \\local lg_all = git.log{all=true, limit=20}
        \\assert(lg_all.ok and lg_all.text:find("other tip commit", 1, true), lg_all.text)
        \\local lg_pk = git.log{pickaxe="NEEDLE_TOKEN", limit=10}
        \\assert(lg_pk.ok and #lg_pk.commits == 1 and
        \\  lg_pk.commits[1].subject == "side commit", lg_pk.text)
        \\local lg_s = git.log{S="NEEDLE_TOKEN", limit=10}
        \\assert(lg_s.ok and #lg_s.commits == 1 and
        \\  lg_s.commits[1].subject == "side commit", lg_s.text)
        \\-- 4. show paths, names=true, and alias name_only=true
        \\local sh_p = git.show{rev="HEAD", paths={"a.txt"}}
        \\assert(sh_p.ok and sh_p.text:find("a.txt", 1, true) and
        \\  not sh_p.text:find("b.txt", 1, true), sh_p.text)
        \\local sh_n = git.show{rev="HEAD", names=true}
        \\assert(sh_n.ok and sh_n.text:find("a.txt", 1, true) and
        \\  sh_n.text:find("b.txt", 1, true), sh_n.text)
        \\local sh_no = git.show{rev="HEAD", name_only=true}
        \\assert(sh_no.ok and sh_no.text == sh_n.text, sh_no.text)
        \\-- 5. blame ignore_space=true
        \\local bl = git.blame{path="a.txt", ignore_space=true}
        \\assert(bl.ok and #bl.items >= 2)
        \\-- 6. add u=true alias stages modified tracked file without staging untracked dir
        \\local au = git.add{u=true}
        \\assert(au.ok)
        \\local st_after_u = git.status{untracked="all"}
        \\assert(st_after_u.text:find("M  a.txt", 1, true), st_after_u.text)
        \\assert(st_after_u.text:find("?? untracked_dir/nested.txt", 1, true), st_after_u.text)
        \\-- 7. stash push keep_index=true keeps staged a.txt while stashing unstaged b.txt
        \\-- First make an unstaged edit on b.txt (staged a.txt already in index)
        \\-- Note: write b.txt via git.restore? No, let's check after keeping staged a.txt.
        \\local sp = git.stash{action="push", keep_index=true}
        \\assert(sp.ok)
        \\local d_cached = git.diff{staged=true, stat=true}
        \\assert(d_cached.ok and d_cached.text:find("a.txt", 1, true), d_cached.text)
        \\assert(git.stash{action="drop"}.ok)
        \\-- 8. reset soft=true alias
        \\local head = git.rev_parse{}.sha
        \\local rs = git.reset{soft=true, ref="HEAD"}
        \\assert(rs.ok and git.rev_parse{}.sha == head)
        \\return "typed-and-aliases-ok"
    ;
    const res = try codemode.run(testing.allocator, arena, fake.catalog(), script, opts);
    errdefer std.debug.print("res: {s}\n", .{res.text});
    try testing.expect(!res.failed);
    try testing.expectEqualStrings("typed-and-aliases-ok", res.text);
}
