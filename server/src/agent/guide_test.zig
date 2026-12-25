//! Tests for agent guide hints, phase tracking, and routing (extracted from guide.zig).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Guide = @import("guide.zig");
const phase_module = @import("guide_phase.zig");
const composite_module = @import("guide_composite.zig");
const tree_print = @import("tree_print.zig");
const effort_escalate = @import("effort_escalate.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const Tools = @import("tools.zig").Tools;

const GUIDE_HINT_MAX = Guide.GUIDE_HINT_MAX;
const PREFIX = Guide.PREFIX;
const TEXT = Guide.TEXT;
const RouteRefusal = Guide.RouteRefusal;
const Call = Guide.Call;
const Context = Guide.Context;
const test_file = Guide.test_file;

const testing = std.testing;
fn hint_batch(
    guide: *Guide,
    arena: *std.heap.ArenaAllocator,
    context: Context,
    calls: []const Call,
) ![]const u8 {
    // The parent call id and ordinals have already been resolved in Call.nested.
    const line = try turn_batch(guide, arena, context, &.{script_of(calls)});
    return if (std.mem.startsWith(u8, line, PREFIX)) line[PREFIX.len..] else line;
}

const HINT_CONTEXT: Context = .{ .io = testing.io, .cwd = "/w" };

fn expect_no_hint_prefix(prefix: []const u8, line: []const u8) !void {
    if (std.mem.startsWith(u8, line, prefix)) {
        std.debug.print("unexpected prefix {s}:\n{s}\n", .{ prefix, line });
        return error.TestUnexpectedResult;
    }
}

fn expect_hint_fragment(fragment: []const u8, line: []const u8) !void {
    if (std.mem.find(u8, line, fragment) == null) {
        std.debug.print("expected fragment:\n{s}\nactual:\n{s}\n", .{ fragment, line });
        return error.TestUnexpectedResult;
    }
}

test "guide hint reference wait" {
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const wait = "If this command waits for a job or a file: " ++
        "wait_for returns as soon as the line " ++
        "appears and stops at its timeout; a fixed sleep always waits the whole time.";
    const file = try hint_batch(&a, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"sleep 30; tail -5 run.log\"}",
    }});
    const prefix = wait ++ "\nlocal r = wait_for{path=\"<the file it waits for>\", " ++
        "match=\"<the line that means done>\", seconds=120}";
    try testing.expectEqualStrings(prefix, file[0..@min(prefix.len, file.len)]);
    const job = try hint_batch(&a, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"nohup ./run.sh > log 2>&1 & sleep 300\"}",
    }});
    try expect_hint_fragment("background=true", job);
    try expect_hint_fragment(
        "wait_for{job=j, match=\"<the line that means done>\", seconds=300}",
        job,
    );
    try expect_no_hint_prefix(wait, try hint_batch(&a, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"sleep 60\"}",
    }}));
    try expect_no_hint_prefix(wait, try hint_batch(&b, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"sleep 2 && ls\"}",
    }}));
    try expect_no_hint_prefix(wait, try hint_batch(&b, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"time_sleep 30\"}",
    }}));
    try expect_no_hint_prefix(wait, try hint_batch(&b, &arena, HINT_CONTEXT, &.{
        .{ .name = "edit", .args = "{\"path\":\"/w/a.txt\"}" },
        .{ .name = "bash", .args = "{\"command\":\"sleep 30\"}" },
    }));
}

test "guide hint reference subagents" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const status: Call = .{ .name = "subagent", .args = "{\"action\":\"status\",\"id\":\"yw_1\"}" };
    const prefix = "If you check several subagents: subagent.status{activity=true} " ++
        "gives one line " ++
        "per running subagent of yours, in one call. It only reads.";
    const single = try hint_batch(&guide, &arena, HINT_CONTEXT, &.{status});
    try expect_no_hint_prefix(prefix, single);
    try expect_no_hint_prefix(prefix, try hint_batch(&guide, &arena, HINT_CONTEXT, &.{
        status, status,
    }));
    try expect_no_hint_prefix(prefix, try hint_batch(&guide, &arena, HINT_CONTEXT, &.{
        .{ .name = "subagent", .args = "{\"action\":\"start\",\"id\":\"yw_1\"}" },
        .{ .name = "subagent", .args = "{\"action\":\"start\",\"id\":\"yw_2\"}" },
    }));
    const want = prefix ++ "\ntext(subagent.status{activity=true})";
    try testing.expectEqualStrings(want, try hint_batch(
        &guide,
        &arena,
        HINT_CONTEXT,
        &.{
            status, .{ .name = "subagent", .args = "{\"action\":\"activity\",\"id\":\"yw_2\"}" },
        },
    ));
}

const BODY_HITS = "src/a.odin:3:x := old_name(1)  [in x 3-3]\n" ++
    "src/a.odin:9:z := old_name(2)  [in z 8-10]\nsrc/b.odin:4:y := old_name  [in y 4-5]\n";
const BODY_GREP: Call = .{
    .name = "grep",
    .args = "{\"pattern\":\"old_name\",\"path\":\"src\"}",
    .text = BODY_HITS,
};

test "guide hint reference body" {
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    var c: Guide = .init(testing.allocator);
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const prefix = "If the next step reads these definitions: " ++
        "one call reads them by name. A grep with " ++
        "body=true returns the definitions with its matches, in the same call; reads change " ++
        "nothing.";
    const two = "\ntext(read{path=\"src/a.odin\", symbols={\"x\", \"z\"}})";
    const multi = try hint_batch(&a, &arena, HINT_CONTEXT, &.{BODY_GREP});
    try testing.expectEqualStrings(
        prefix ++ two ++ "\ntext(read{path=\"src/b.odin\", symbols={\"y\"}})",
        multi,
    );
    const single = try hint_batch(&a, &arena, HINT_CONTEXT, &.{.{
        .name = "grep",
        .args = "{\"pattern\":\"n\",\"path\":\"src/a.odin\"}",
        .text = "3:x := n  [in x 3-3]\n",
    }});
    try testing.expectEqualStrings(
        prefix ++ "\ntext(read{path=\"src/a.odin\", symbols={\"x\"}})",
        single,
    );
    const table: Call = .{
        .name = BODY_GREP.name,
        .args = BODY_GREP.args,
        .text = "summary: 2 occurrences of old_name in 1 file\nshown: all\n" ++
            "\"src/a.odin\"[2]{line,role,enclosing,text:raw}:\n" ++
            "  3,ref,x,x := old_name(1)\n  9,ref,z,z := old_name(2)\n",
    };
    const tabular = try hint_batch(&c, &arena, HINT_CONTEXT, &.{table});
    try testing.expectEqualStrings(prefix ++ two, tabular);
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    _ = try hint_batch(&b, &arena, HINT_CONTEXT, &.{.{ .name = "read" }});
    const no = [_]Call{
        .{
            .name = "grep",
            .args = "{\"pattern\":\"old_name\",\"path\":\"src\",\"body\":true}",
            .text = BODY_HITS,
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"old_name\",\"path\":\"src\",\"expand\":\"definition\"}",
            .text = BODY_HITS,
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"n\",\"path\":\"src\"}",
            .text = BODY_HITS ++ "src/c.odin:1:n  [in w 1-1]\n",
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"n\",\"path\":\"src\"}",
            .text = "src/a.odin:3:n\n",
        },
    };
    for (no) |call| {
        const line = try hint_batch(&b, &arena, HINT_CONTEXT, &.{call});
        try expect_no_hint_prefix(prefix, line);
    }
    try expect_no_hint_prefix(prefix, try hint_batch(&b, &arena, HINT_CONTEXT, &.{
        BODY_GREP, .{ .name = "read", .args = "{\"path\":\"src/a.odin\"}" },
    }));
}

const GUIDE_SEARCH_HITS = "summary: 5 occurrences of retry in 3 files\nshown: all\n" ++
    "\"src/a.odin\"[2]{line,role,enclosing,text:raw}:\n  3,ref,x,retry()\n  9,ref,z,retry()\n" ++
    "\"src/b.odin\"[2]:\n  4,ref,y,retry()\n  7,ref,w,retry()\n" ++
    "\"src/c.odin\"[1]:\n  2,ref,v,retry()\n";

test "guide hint reference search" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    var two: Guide = .init(testing.allocator);
    defer two.deinit();
    const grep: Call = .{
        .name = "grep",
        .args = "{\"pattern\":\"retry\",\"path\":\"src\"}",
        .text = GUIDE_SEARCH_HITS,
    };
    const prefix = "Hits in";
    const intro = ", shown as lines. If you will read the code around them: " ++
        "one call returns each hit with the whole " ++
        "definition it is in, so there are no offsets to work out. It only reads. Limit: the " ++
        "result has a size budget; a long body is cut at a line, later bodies are left out, " ++
        "and the result says so.";
    try testing.expectEqualStrings("Hits in 3 files" ++ intro ++
        "\ntext(grep{pattern=\"retry\", path=\"src\", body=true})", try hint_batch(
        &a,
        &arena,
        HINT_CONTEXT,
        &.{grep},
    ));
    try expect_no_hint_prefix(prefix, try hint_batch(&a, &arena, HINT_CONTEXT, &.{grep}));
    try testing.expectEqualStrings(
        "Hits in 4 files" ++ intro ++
            "\ntext(grep{pattern=\"retry\", path=\"src\", body=true})\n" ++
            "text(grep{pattern=\"send_all\", path=\"src/net\", body=true})",
        try hint_batch(&two, &arena, HINT_CONTEXT, &.{ grep, .{
            .name = "grep",
            .args = "{\"pattern\":\"send_all\",\"path\":\"src/net\"}",
            .text = "summary: 3 occurrences of send_all in 1 file\n",
        } }),
    );
    const no = [_]Call{
        .{
            .name = "grep",
            .args = "{\"pattern\":\"retry|again\",\"path\":\"src\"}",
            .text = GUIDE_SEARCH_HITS,
        },
        .{
            .name = grep.name,
            .args = grep.args,
            .text = "summary: 2 occurrences of retry in 1 file\n",
        },
        .{
            .name = grep.name,
            .args = grep.args,
            .text = "summary: 41 occurrences of retry in 9 files\n",
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"retry\",\"path\":\"src\",\"expand\":\"definition\"}",
            .text = GUIDE_SEARCH_HITS,
        },
    };
    for (no) |call| {
        var b: Guide = .init(testing.allocator);
        defer b.deinit();
        try expect_no_hint_prefix(prefix, try hint_batch(&b, &arena, HINT_CONTEXT, &.{call}));
    }
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    try expect_no_hint_prefix(prefix, try hint_batch(&b, &arena, HINT_CONTEXT, &.{
        grep, .{ .name = "read", .args = "{\"path\":\"src/a.odin\"}" },
    }));
    var scouted: Guide = .init(testing.allocator);
    defer scouted.deinit();
    _ = try hint_batch(&scouted, &arena, HINT_CONTEXT, &.{.{
        .name = "query",
        .text = "Evidence s1-ab (scope: src; files as of now).",
    }});
    try expect_no_hint_prefix(prefix, try hint_batch(&scouted, &arena, HINT_CONTEXT, &.{grep}));
    var explored: Guide = .init(testing.allocator);
    defer explored.deinit();
    const none = try explored.hint(arena.allocator(), HINT_CONTEXT, &.{grep}, true);
    try testing.expectEqualStrings("", none);
}

test "guide hint reference edits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    const hint_text = "If these edits are one change repeated in several files " ++
        "(a call replaced, plus " ++
        "the line it needs, such as an import): one edit{} call reads each file once, " ++
        "applies the steps in order and writes it once. Nothing is written when expect " ++
        "differs from the total. Limit: an insert is a whole line next to the statement of " ++
        "the first match of its regex (last=true: the last); a file without a match is not " ++
        "changed and is listed in missing.";
    const one: Call = .{
        .name = "edit",
        .args = "{\"path\":\"/w/src/a.c\",\"old\":\"old(\",\"new\":\"new(\"}",
    };
    const two: Call = .{ .name = "edit", .args = "{\"path\":\"/w/src/a.c\"," ++
        "\"old\":\"#include <a.h>\",\"new\":\"#include <a.h>\\n#include <b.h>\"}" };
    const other: Call = .{
        .name = "edit",
        .args = "{\"path\":\"/w/src/b.c\",\"old\":\"old(\",\"new\":\"new(\"}",
    };
    try testing.expect(!has(try hint_batch(&a, &arena, HINT_CONTEXT, &.{one}), hint_text));
    try testing.expect(!has(try hint_batch(&a, &arena, HINT_CONTEXT, &.{ one, two }), hint_text));
    const line = try hint_batch(&a, &arena, HINT_CONTEXT, &.{ one, two, other });
    try expect_hint_fragment(hint_text, line);
    try expect_hint_fragment(
        "local r = grep{pattern=\"old(\", path=\"<folder>\", literal=true}",
        line,
    );
    try expect_hint_fragment(
        "text(edit{paths=r.qid, steps={{find=\"old(\", with=\"new(\"}, " ++
            "{insert=\"#include <b.h>\", after=\"<a regex of the line it follows>\", last=true}}})",
        line,
    );
    try testing.expect(!has(line, "dry=true"));
    try testing.expect(!has(line, "unless"));
    const pair = [_]Call{ one, other };
    const second = try hint_batch(&a, &arena, HINT_CONTEXT, &pair);
    try expect_hint_fragment("{insert=\"<the line to add>\"", second);
    try testing.expect(!has(try hint_batch(&a, &arena, HINT_CONTEXT, &pair), hint_text));
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    try testing.expect(!has(try hint_batch(&b, &arena, HINT_CONTEXT, &.{one}), hint_text));
    const copied = try hint_batch(&b, &arena, HINT_CONTEXT, &.{
        .{ .name = "grep", .args = "{\"pattern\":\"old(\",\"path\":\"/w/src\",\"literal\":true," ++
            "\"glob\":\"*.c\",\"ignoreCase\":true}" },
        other,
    });
    try expect_hint_fragment(hint_text, copied);
    try expect_hint_fragment(
        "local r = grep{pattern=\"old(\", path=\"src\", literal=true, " ++
            "glob=\"*.c\", ignoreCase=true}",
        copied,
    );
    var c: Guide = .init(testing.allocator);
    defer c.deinit();
    var failed = one;
    failed.failed = true;
    _ = try hint_batch(&c, &arena, HINT_CONTEXT, &.{failed});
    try testing.expect(!has(try hint_batch(&c, &arena, HINT_CONTEXT, &.{other}), hint_text));
    var d: Guide = .init(testing.allocator);
    defer d.deinit();
    try testing.expectEqualStrings(
        "",
        try d.hint_edits(arena.allocator(), HINT_CONTEXT, &pair, true),
    );
    d.phase.phase = .failed;
    d.failed = true;
    try testing.expectEqualStrings(
        "",
        try d.hint_edits(arena.allocator(), HINT_CONTEXT, &pair, false),
    );
    try testing.expectEqual(0, d.fired.get(.edits));
    var e: Guide = .init(testing.allocator);
    defer e.deinit();
    var replace = script_of(&.{
        .{ .name = "write", .args = "{\"path\":\"/w/src/a.c\"}" },
        .{ .name = "write", .args = "{\"path\":\"/w/src/b.c\"}" },
    });
    replace.args = "{\"code\":\"edit{find=\\\"old(\\\",with=\\\"new(\\\"," ++
        "glob=\\\"src/*.c\\\"}\"}";
    try testing.expect(!has(try turn_batch(&e, &arena, HINT_CONTEXT, &.{replace}), hint_text));
    const again = try hint_batch(&e, &arena, HINT_CONTEXT, &.{ two, .{
        .name = "edit",
        .args = "{\"path\":\"/w/src/b.c\",\"old\":\"#include <a.h>\"," ++
            "\"new\":\"#include <a.h>\\n#include <b.h>\"}",
    } });
    try expect_hint_fragment("{find=\"old(\", with=\"new(\"}, {insert=\"#include <b.h>\"", again);
    var f: Guide = .init(testing.allocator);
    defer f.deinit();
    var bulk = script_of(&.{});
    bulk.args = "{\"code\":\"edit{paths={'a'},steps={{insert='x'}}}\"}";
    _ = try turn_batch(&f, &arena, HINT_CONTEXT, &.{bulk});
    try testing.expect(!has(try hint_batch(&f, &arena, HINT_CONTEXT, &pair), hint_text));
}

fn guide_hint_read(arena: Allocator, path: []const u8) !Call {
    return .{ .name = "read", .args = try arena.print("{{\"path\":\"{s}\"}}", .{path}) };
}

test "guide hint reference tests" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    try tmp.dir.createDir(testing.io, "src", .default_dir);
    for ([_][]const u8{ "a", "b", "c" }) |stem| {
        var name: [32]u8 = undefined;
        const source = try std.mem.print(&name, "src/{s}.odin", .{stem});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = source, .data = "package a\n" });
        const sibling = try std.mem.print(&name, "src/{s}_test.odin", .{stem});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = sibling, .data = "package a\n" });
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/n.odin", .data = "package a\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/big.py", .data = "x = 1\n" });
    const py_line = "x = 1\n";
    var big: [801 * py_line.len]u8 = undefined;
    for (0..801) |i| @memcpy(big[i * py_line.len ..][0..py_line.len], py_line);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/test_big.py", .data = &big });
    const context: Context = .{ .io = testing.io, .cwd = cwd };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var input: std.heap.ArenaAllocator = .init(testing.allocator);
    defer input.deinit();
    const args = input.allocator();
    const full_path = try args.print("{s}/src/a.odin", .{cwd});
    const read_a = try guide_hint_read(args, "src/a.odin");
    const read_b = try guide_hint_read(args, "src/b.odin");
    const read_test = try guide_hint_read(args, "src/a_test.odin");
    // An edit of a file with no test file: the batch edits, and only the reads name a source.
    const edit_n: Call = .{
        .name = "edit",
        .args = "{\"path\":\"src/n.odin\",\"lines\":[1,1],\"replace\":\"b\"}",
    };
    const hint = "\n" ++ PREFIX ++ "Tests of ";
    // Read-only role (can_edit=false) gets no tests hint on turn-1 read.
    var ro: Guide = .init(testing.allocator);
    defer ro.deinit();
    var ro_ctx = context;
    ro_ctx.can_edit = false;
    try testing.expect(std.mem.find(u8, try hint_batch(&ro, &arena, ro_ctx, &.{read_a}), hint) ==
        null);
    // Turn-1 read when can_edit=true gives concise non-imperative sibling test once per session.
    const early_hint = "\n" ++ PREFIX ++ "Sibling test: ";
    var early: Guide = .init(testing.allocator);
    defer early.deinit();
    const early_out = try hint_batch(&early, &arena, context, &.{read_a});
    try testing.expectStringEndsWith(early_out, early_hint ++ "src/a_test.odin");
    try testing.expect(std.mem.find(u8, early_out, "outline=true") == null);
    try testing.expect(std.mem.find(u8, early_out, "Add read{") == null);
    const second_early = try hint_batch(&early, &arena, context, &.{read_b});
    try testing.expect(std.mem.find(u8, second_early, early_hint) == null);
    // Turn-1 read with >800L sibling test notes tail=120 concisely.
    var early_big: Guide = .init(testing.allocator);
    defer early_big.deinit();
    const early_big_out = try hint_batch(&early_big, &arena, context, &.{
        try guide_hint_read(args, "src/big.py"),
    });
    try testing.expectStringEndsWith(
        early_big_out,
        early_hint ++ "src/test_big.py (tail=120)",
    );
    // Edit batch with unread sibling test fires once per session.
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    const first = try hint_batch(&a, &arena, context, &.{
        try guide_hint_read(args, full_path),
        edit_n,
    });
    try testing.expectStringEndsWith(
        first,
        hint ++ "a.odin: src/a_test.odin. Add read{path=\"src/a_test.odin\"} to your next script.",
    );
    try testing.expect(std.mem.find(u8, try hint_batch(&a, &arena, context, &.{
        read_b,
        edit_n,
    }), hint) == null);
    // A file the batch changed is already being edited: its read or edit names no tests.
    const edit_b: Call = .{
        .name = "edit",
        .args = "{\"path\":\"src/b.odin\",\"lines\":[1,1],\"replace\":\"b\"}",
    };
    for ([_][]const Call{ &.{edit_b}, &.{ read_b, edit_b } }) |calls| {
        var edited: Guide = .init(testing.allocator);
        defer edited.deinit();
        try testing.expect(std.mem.find(u8, try hint_batch(&edited, &arena, context, calls), hint) ==
            null);
    }
    // A whole read of the test file in an earlier script counts as read.
    var whole: Guide = .init(testing.allocator);
    defer whole.deinit();
    _ = try hint_batch(&whole, &arena, context, &.{.{
        .name = "read",
        .args = "{\"path\":\"src/a_test.odin\",\"whole\":true}",
    }});
    try testing.expect(std.mem.find(u8, try hint_batch(&whole, &arena, context, &.{
        read_a,
        edit_n,
    }), hint) == null);
    var py: Guide = .init(testing.allocator);
    defer py.deinit();
    const tail_hint = hint ++
        "big.py: src/test_big.py. Add read{path=\"src/test_big.py\", tail=120} " ++
        "to your next script.";
    const py_result = try hint_batch(&py, &arena, context, &.{
        try guide_hint_read(args, "src/big.py"),
        edit_n,
    });
    try testing.expectStringEndsWith(py_result, tail_hint);
    try testing.expect(std.mem.find(u8, py_result, "outline=true") == null);
    const no = [_][]const Call{
        &.{ read_a, read_test, edit_n },
        &.{ try guide_hint_read(args, "src/n.odin"), edit_n },
        &.{ read_a, read_b, try guide_hint_read(args, "src/c.odin"), edit_n },
    };
    for (no) |calls| {
        var n: Guide = .init(testing.allocator);
        defer n.deinit();
        try testing.expect(std.mem.find(u8, try hint_batch(&n, &arena, context, calls), hint) ==
            null);
    }
    var r: Guide = .init(testing.allocator);
    defer r.deinit();
    _ = try hint_batch(&r, &arena, context, &.{read_test});
    try testing.expect(std.mem.find(u8, try hint_batch(&r, &arena, context, &.{
        read_a,
        edit_n,
    }), hint) == null);
}

/// One batch's guide text, with a fresh arena per batch.
fn run_batch(
    guide: *Guide,
    arena_state: *std.heap.ArenaAllocator,
    context: Context,
    calls: []const Call,
) ![]const u8 {
    _ = arena_state.reset(.retain_capacity);
    return guide.hints(arena_state.allocator(), context, calls, false);
}

test "guide: Subagents fires for 2 status calls, at most GUIDE_HINT_MAX times a session" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const one = [_]Call{.{ .name = "subagent", .args = "{\"action\":\"status\",\"id\":\"w1\"}" }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &one));
    const two = [_]Call{
        one[0],
        .{ .name = "subagent", .args = "{\"action\":\"activity\",\"id\":\"w2\"}" },
    };
    const text = try run_batch(&guide, &arena, context, &two);
    try testing.expect(std.mem.startsWith(u8, text, PREFIX ++ "If you check several subagents"));
    try testing.expect(std.mem.endsWith(u8, text, "text(subagent.status{activity=true})"));
    try testing.expect((try run_batch(&guide, &arena, context, &two)).len > 0);
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &two));
    try testing.expectEqual(@as(u8, GUIDE_HINT_MAX), guide.fired.get(.subagents));
}

test "guide: Wait names wait_for with a job for a background command, a file otherwise" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const short = [_]Call{.{ .name = "bash", .args = "{\"command\":\"sleep 2\"}" }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &short));
    const job = [_]Call{.{ .name = "bash", .args = "{\"command\":\"make & sleep 30\"}" }};
    const job_text = try run_batch(&guide, &arena, context, &job);
    try testing.expect(std.mem.find(u8, job_text, "background=true") != null);
    try testing.expect(std.mem.find(u8, job_text, "seconds=120") != null);
    const file = [_]Call{.{ .name = "bash", .args = "{\"command\":\"sleep 300; cat out.log\"}" }};
    const file_text = try run_batch(&guide, &arena, context, &file);
    try testing.expect(std.mem.find(u8, file_text, "wait_for{path=") != null);
    try testing.expect(std.mem.find(u8, file_text, "seconds=300") != null);
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &file));
}

const ROOT_FORMS = std.StaticStringMap([]const u8).initComptime(.{
    .{
        "grep -rn retry_after /deps/pkg",
        "text(grep{pattern=[=[retry_after]=], path=\"deps:pkg\"})",
    },
    .{ "ls /deps", "text(grep{path=\"deps:\"})" },
    .{ "cat /deps/pkg/a.x", "text(read{path=\"deps:pkg/a.x\"})" },
});

fn test_root_hint(_: *anyopaque, _: Allocator, command: []const u8) error{OutOfMemory}![]const u8 {
    return ROOT_FORMS.get(command) orelse "";
}

fn script_of(nested: []const Call) Call {
    return .{ .name = "codemode", .args = "{\"code\":\"x\"}", .nested = nested };
}

/// One batch's whole guide text (`turn`: a script's nested calls count), fresh arena.
fn turn_batch(
    guide: *Guide,
    arena_state: *std.heap.ArenaAllocator,
    context: Context,
    calls: []const Call,
) ![]const u8 {
    _ = arena_state.reset(.retain_capacity);
    return guide.turn(arena_state.allocator(), context, calls, false);
}

test "guide: Root gives the path tool's call by root name, at most GUIDE_HINT_MAX times" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var vtable = Tools.none.vtable.*;
    vtable.root_hint = test_root_hint;
    const tools: Tools = .{ .context = Tools.none.context, .vtable = &vtable };
    const context: Context = .{ .io = testing.io, .cwd = "/w", .tools = tools };
    const root = PREFIX ++ comptime TEXT.get(.root);
    const project = [_]Call{.{ .name = "bash", .args = "{\"command\":\"grep -rn x src\"}" }};
    const in_project = try turn_batch(&guide, &arena, context, &.{script_of(&project)});
    try testing.expect(!std.mem.startsWith(u8, in_project, root));
    const grep = [_]Call{
        .{ .name = "bash", .args = "{\"command\":\"grep -rn retry_after /deps/pkg\"}" },
    };
    try testing.expectEqualStrings(
        root ++ "\ntext(grep{pattern=[=[retry_after]=], path=\"deps:pkg\"})",
        try turn_batch(&guide, &arena, context, &.{script_of(&grep)}),
    );
    const top = [_]Call{.{ .name = "bash", .args = "{\"command\":\"ls /deps\"}" }};
    try testing.expectEqualStrings(
        root ++ "\ntext(grep{path=\"deps:\"})",
        try turn_batch(&guide, &arena, context, &top),
    );
    const cat = [_]Call{.{ .name = "bash", .args = "{\"command\":\"cat /deps/pkg/a.x\"}" }};
    const third = try turn_batch(&guide, &arena, context, &.{script_of(&cat)});
    try testing.expect(!std.mem.startsWith(u8, third, root));
    try testing.expectEqual(GUIDE_HINT_MAX, guide.fired.get(.root));

    // A batch with an edit gets no Root hint.
    var other: Guide = .init(testing.allocator);
    defer other.deinit();
    const edit = [_]Call{ .{ .name = "edit", .args = "{\"path\":\"src/a.x\"}" }, cat[0] };
    const edited = try turn_batch(&other, &arena, context, &.{script_of(&edit)});
    try testing.expect(std.mem.find(u8, edited, comptime TEXT.get(.root)) == null);
}

test "guide: Search fires once for a literal grep with hits to read and no read" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io, .cwd = "/p" };
    const regex = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"a.*b\",\"path\":\"src\"}",
        .text = "summary: 5 occurrences of a.*b in 3 files",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &regex));
    const grep = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"retry\",\"path\":\"/p/src\"}",
        .text = "summary: 5 occurrences of retry in 3 files",
    }};
    const text = try run_batch(&guide, &arena, context, &grep);
    try testing.expectEqualStrings(PREFIX ++ "Hits in 3 files, shown as lines. " ++
        comptime TEXT.get(.search) ++
            "\ntext(grep{pattern=\"retry\", path=\"src\", body=true})", text);
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &grep));
    try testing.expectEqual(@as(u8, 1), guide.fired.get(.search));
}

test "guide: a nested structured grep leaves the phase line in place" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const grep: Call = .{
        .name = "grep",
        .args = "{\"pattern\":\"func\",\"path\":\"src\"}",
        .text = "summary: 3 occurrences of func in 2 files\n",
        .structured = true,
    };
    const script: Call = .{ .name = "codemode", .args = "{}", .nested = &.{grep} };
    const line = try guide.turn(arena.allocator(), .{ .io = testing.io }, &.{script}, false);
    try testing.expectEqualStrings(PREFIX ++ "No change yet. Next: the remaining reads in one " ++
        "call. Edit when you can name the place, the existing code it reuses and the done " ++
        "check. For a question, answer once each figure is confirmed by a read; a figure that " ++
        "a result of this turn gives needs no second count.", line);
    try testing.expectEqual(0, guide.fired.get(.search));
}

test "guide: Body reads 1 to 3 enclosing definitions by name; more gives none" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    // A search already ran, so the Search hint is out of the way.
    guide.scouted = true;
    const two = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"send\"}",
        .text = "src/a.zig:10: send()  [in run 5-20]\nsrc/a.zig:30: send()  [in stop 25-40]",
    }};
    var structured = two;
    structured[0].structured = true;
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &structured));
    try testing.expectEqualStrings(
        PREFIX ++ comptime TEXT.get(
            .body,
        ) ++ "\ntext(read{path=\"src/a.zig\", symbols={\"run\", \"stop\"}})",
        try run_batch(&guide, &arena, context, &two),
    );
    const four = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"send\"}",
        .text = "a.zig:1: x  [in a 1-2]\na.zig:3: x  [in b 3-4]\na.zig:5: x  [in c " ++
            "5-6]\na.zig:7: x  [in d 7-8]",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &four));
    const then_read = [_]Call{ two[0], .{ .name = "read", .args = "{\"path\":\"src/a.zig\"}" } };
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &then_read));
    const already_bodies = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"send\"}",
        .text = "run · src/a.zig:5-20 · 16 lines\n" ++
            "     5\tfn run() void {\n" ++
            "    10\t    // src/a.zig:10: send()  [in run 5-20]\n" ++
            "    20\t}\n",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &already_bodies));
}

test "guide hint reference clone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    const scout: Call = .{
        .name = "query",
        .args = "{\"path\":\"src\"}",
        .text = "Evidence s1-ab (scope: src; files as of now). Rows are verbatim.",
    };
    const skip: Call = .{ .name = "subagent", .args = "{\"action\":\"start\"," ++
        "\"task\":\"Fix src/a.odin\",\"query_skip\":\"known target\"}" };
    _ = try hint_batch(&a, &arena, HINT_CONTEXT, &.{scout});
    const expected = "This start passes no code evidence, so the subagent begins from the brief " ++
        "only. s1-ab (src) is already in this session: a clone hands it to the next subagent " ++
        "without a rerun. Limit: a clone is the stored result; the subagent sees which files " ++
        "changed since.\nsubagent.code{task=[=[<goal, scope, check, report>]=], " ++
        "query={{clone=\"s1-ab\"}}}";
    try testing.expectEqualStrings(expected, try hint_batch(&a, &arena, HINT_CONTEXT, &.{skip}));
    try testing.expect(!has(try hint_batch(&a, &arena, HINT_CONTEXT, &.{skip}), "clone="));
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    try testing.expect(!has(try hint_batch(&b, &arena, HINT_CONTEXT, &.{skip}), "clone="));
    var c: Guide = .init(testing.allocator);
    defer c.deinit();
    _ = try hint_batch(&c, &arena, HINT_CONTEXT, &.{.{
        .name = "query",
        .text = "Evidence s2-cd (scope: lib; files as of now).",
    }});
    try testing.expect(!has(try hint_batch(&c, &arena, HINT_CONTEXT, &.{skip}), "clone="));
    var d: Guide = .init(testing.allocator);
    defer d.deinit();
    _ = try hint_batch(&d, &arena, HINT_CONTEXT, &.{scout});
    const start: Call = .{ .name = "subagent", .args = "{\"action\":\"start\"," ++
        "\"task\":\"Fix src/a.odin\",\"query\":[{\"clone\":\"s1-ab\"}]}" };
    const known = try hint_batch(&d, &arena, HINT_CONTEXT, &.{start});
    try testing.expect(!has(known, "clone=\"s1-ab\"}}}"));
}

test "guide: Edits fills one edit{steps} call for one pair in 2 files; edit{steps} stops it" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const first = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"a.zig\",\"old\":\"old_name(\",\"new\":\"new_name(\"}",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &first));
    const second = [_]Call{.{ .name = "edit", .args = "{\"path\":\"b.zig\",\"edits\":[{\"old" ++
        "\":\"old_name(\",\"new\":\"new_name(\"},{\"old\":\"const a = 1;\"," ++
        "\"new\":\"const a = 1;\\nconst b = 2;\"}]}" }};
    const text = try run_batch(&guide, &arena, context, &second);
    try testing.expect(std.mem.startsWith(u8, text, PREFIX ++ comptime TEXT.get(.edits)));
    try testing.expect(std.mem.find(u8, text, "old_name(") != null);
    try testing.expect(std.mem.find(u8, text, "const b = 2;") != null);
    const script = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"edit{steps={}}\"}" }};
    _ = try run_batch(&guide, &arena, context, &script);
    const third = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"c.zig\",\"old\":\"old_name(\",\"new\":\"new_name(\"}",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &third));
}

test "guide: a failed phase or an explored batch gets no hint" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const two = [_]Call{
        .{ .name = "subagent", .args = "{\"action\":\"status\",\"id\":\"w1\"}" },
        .{ .name = "subagent", .args = "{\"action\":\"status\",\"id\":\"w2\"}" },
    };
    try testing.expectEqualStrings("", try guide.hints(arena.allocator(), context, &two, true));
    guide.failed = true;
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &two));
    try testing.expectEqual(@as(u8, 0), guide.fired.get(.subagents));
}

test "guide: a refused call is neither a verification nor a mutation" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const refused = [_]Call{
        .{
            .name = "mcp__files__write",
            .args = "{\"path\":\"a.zig\"}",
            .text = "Blocked by the global policy rule",
            .failed = true,
            .refused = true,
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"a.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
            .text = "Blocked",
            .failed = true,
            .refused = true,
        },
        .{
            .name = "bash",
            .args = "{\"command\":\"sleep 60\"}",
            .text = "Blocked",
            .failed = true,
            .refused = true,
        },
    };
    try testing.expectEqualStrings(
        PREFIX ++ comptime phase_module.TEXT.get(.explore),
        try guide.turn(arena.allocator(), context, &refused, false),
    );
    try testing.expect(!guide.mutated);
    try testing.expectEqual(@as(u8, 0), guide.fired.get(.wait));
    // The same edit, run: a mutation.
    var ran = refused[1];
    ran.refused = false;
    ran.failed = false;
    _ = try guide.turn(arena.allocator(), context, &.{ran}, false);
    try testing.expect(guide.mutated);
}

test "guide: a refused plugin call is neither a verification nor a mutation" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const refused = [_]Call{.{
        .name = "plugin__notes__write",
        .args = "{\"path\":\"a.zig\"}",
        .text = "Blocked by the global policy rule",
        .failed = true,
        .refused = true,
    }};
    _ = try guide.turn(arena.allocator(), context, &refused, false);
    try testing.expect(!guide.mutated);
}

test "guide: the phase line reads a script's nested calls and is not sent twice in a row" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    guide.single_read_enabled = false;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io, .cwd = "/p" };
    const explore = PREFIX ++ comptime phase_module.TEXT.get(.explore);
    const read = [_]Call{.{ .name = "read", .args = "{\"path\":\"a.zig\"}" }};
    const look = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"x\"}", .nested = &read }};
    try testing.expectEqualStrings(
        explore,
        try guide.turn(arena.allocator(), context, &look, false),
    );
    try testing.expectEqualStrings("", try guide.turn(arena.allocator(), context, &look, false));
    const edit = [_]Call{
        .{
            .name = "edit",
            .args = "{\"path\":\"/p/src/b.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
        },
    };
    const change = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"y\"}", .nested = &edit }};
    const changed = try guide.turn(arena.allocator(), context, &change, false);
    try testing.expect(std.mem.startsWith(u8, changed, PREFIX ++
        "Changed since the last verification: src/b.zig. Next,"));
    try testing.expect(guide.mutated);
    // A failed nested shell command after the change: the failed phase, with the script as its
    // text.
    const run = [_]Call{
        .{ .name = "bash", .args = "{\"command\":\"make\"}", .text = "exit 2", .failed = true },
    };
    const check = [_]Call{
        .{ .name = "codemode", .args = "{\"code\":\"z\"}", .failed = true, .nested = &run },
    };
    const failed = try guide.turn(arena.allocator(), context, &check, false);
    try testing.expect(std.mem.startsWith(u8, failed, PREFIX ++
        "The verification failed after the edits of src/b.zig."));
    try testing.expect(guide.failed);
}

test "guide: a hint replaces the phase line; a refused nested call is no change" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const status = [_]Call{
        .{ .name = "subagent", .args = "{\"action\":\"status\",\"id\":\"w1\"}" },
        .{ .name = "subagent", .args = "{\"action\":\"status\",\"id\":\"w2\"}" },
    };
    const script = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"x\"}", .nested = &status }};
    const text = try guide.turn(arena.allocator(), context, &script, false);
    try testing.expect(std.mem.startsWith(u8, text, PREFIX ++ "If you check several subagents"));
    const refused = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"a.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
        .failed = true,
        .refused = true,
    }};
    const blocked = [_]Call{
        .{ .name = "codemode", .args = "{\"code\":\"y\"}", .failed = true, .nested = &refused },
    };
    _ = try guide.turn(arena.allocator(), context, &blocked, false);
    try testing.expect(!guide.mutated);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);
}

// A structured tests{} call does not raise: its report decides the failure (the reference's
// guide, lines 264-270), and the failed line comes after the edits.
test "guide: a test_run report with ok false fails the run before it when the run did not fail" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.zig", .data = "const a = 1;\n" });
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const context: Context = .{ .io = testing.io, .cwd = cwd };
    // The script's record: test_run's command action, the run, test_run's parse action.
    const nested = [_]Call{ .{
        .name = "edit",
        .args = try arena.print("{{\"path\":\"{s}/src/a.zig\"}}", .{cwd}),
    }, .{
        .name = "test_run",
        .args = "{\"action\":\"command\",\"args\":[\"src\"],\"kind\":\"tests\",\"names\":[]}",
    }, .{
        .name = "bash",
        .args = "{\"command\":\"./test.sh src > /tmp/out/tests-1.txt 2>&1\"}",
    }, .{
        .name = "test_run",
        .args = "{\"action\":\"parse\",\"args\":[\"src\"],\"kind\":\"tests\"}",
        .text = "{\"ok\":false,\"kind\":\"tests\",\"failed\":1}",
    } };
    const batch = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"x\"}", .nested = &nested }};
    const line = try guide.turn(arena, context, &batch, false);
    try testing.expectEqual(phase_module.Phase.failed, guide.phase.phase);
    try testing.expectEqualStrings("tests{packages={\"src\"}}", guide.phase.tests_call);
    try testing.expectEqualStrings(PREFIX ++ "The verification failed after the edits of " ++
        "src/a.zig. Next, one call: fix from this output, then rerun the same verification " ++
        "and the wider one only if it passes:\n<the fix>\nlocal r = tests{packages={\"src\"}}" ++
        "\nif not r.ok then text(r) return end\n" ++
        phase_module.WHY ++ phase_module.WHY_EXPECT ++ ".", line);
}

test "guide: test_file knows test names and folders" {
    for ([_][]const u8{
        "a_test.zig",
        "test_a.py",
        "x/a.test.ts",
        "a.spec.js",
        "tests/a.zig",
        "src/__tests__/a.js",
    }) |path| try testing.expect(test_file(path));
    for ([_][]const u8{ "a.zig", "src/latest.zig", "contest/a.zig" }) |path|
        try testing.expect(!test_file(path));
}

fn test_git(io: std.Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    const head = [_][]const u8{
        "-C",
        cwd,
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@example.com",
        "-c",
        "commit.gpgsign=false",
    };
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..][0..args.len], args);
    const result = try @import("safe_root").run_git(
        testing.allocator,
        io,
        .{ .args = argv[0 .. head.len + args.len] },
    );
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!result.term.eql(.success)) return error.GitFailed;
}

test "guide: a file a shell command changed is a change; the same tree again is none" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = io, .cwd = cwd };
    try guide.begin(io, cwd);
    // The command wrote b.txt: a change after it, with no known file.
    const make = [_]Call{.{ .name = "bash", .args = "{\"command\":\"make\"}" }};
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "out" });
    const changed = try guide.turn(arena.allocator(), context, &make, false);
    try testing.expect(std.mem.startsWith(u8, changed, PREFIX ++
        "Changed since the last verification: files a command changed. Next,"));
    // The same command leaves the tree as it was: it verifies the change.
    const checked = try guide.turn(arena.allocator(), context, &make, false);
    try testing.expectEqualStrings(PREFIX ++ "A verification passed after the last edit of " ++
        "files a command changed. If it covers the request, answer; else run the one that " ++
        "does, once.", checked);
    // A commit changes no file.
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "b" });
    _ = try guide.turn(arena.allocator(), context, &make, false);
    try testing.expectEqual(phase_module.Phase.checked, guide.phase.phase);
}

test "guide: a successful final gate verifies the file it produced" {
    for ([_]bool{ true, false }) |use_git| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        if (use_git) {
            try test_git(testing.io, cwd, &.{ "init", "-q" });
        } else {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git", .data = "invalid" });
        }
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        try guide.begin(testing.io, cwd);
        try testing.expectEqual(use_git, guide.print.?.git);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "artifact", .data = "output" });
        const line = try guide.turn(arena, .{ .io = testing.io, .cwd = cwd }, &.{.{
            .name = "codemode",
            .nested = &.{ .{ .name = "bash" }, .{ .name = "gate" } },
        }}, false);
        try testing.expectEqualStrings(PREFIX ++ "Done: a declared check that covers the " ++
            "changed files passed after the last edit of files a command changed. Next: the " ++
            "steps the request still asks for, then answer; a wider run repeats a passed " ++
            "check and costs a round trip.", line);
    }
}

test "guide: a disabled first batch makes no tree print" {
    // A print allocates before starting Git. No allocation or command is permitted here.
    var guide: Guide = .init(testing.failing_allocator);
    defer guide.deinit();
    guide.pieces = .empty;
    try guide.begin(testing.io, "unused");
    try testing.expectEqual(null, guide.print);
}

test "guide: an external save after the first script baseline appears in this result" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    try guide.begin(io, cwd);
    const script = [_]Call{.{ .name = "bash", .args = "{\"command\":\"make\"}" }};
    // The editor saves after the first script ends and before the guide publishes its result.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "out" });
    const after: Context = .{ .io = io, .cwd = cwd };
    const first = try guide.turn(arena.allocator(), after, &script, false);
    try testing.expect(std.mem.startsWith(u8, first, PREFIX ++
        "Changed since the last verification: files a command changed. Next,"));
    try testing.expectEqual(try tree_print.of(testing.allocator, io, cwd, .{}), guide.print.?);
}

test "guide: failed check that stopped a kept run keeps the line's head; the resume line gets C1" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const a = 1;\nconst b = x;\n" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }};
    _ = try guide.turn(arena.allocator(), .{ .io = io, .cwd = cwd }, &edit, false);
    const stop = "src/a.zig:2:1: error: x\nresume: run r1 kept (s2's outcome stopped it before " ++
        "s3). If a fix lets s3 run unchanged: one call resume{run=\"r1\", code=[[...]]} runs " ++
        "your code, then s3 with the kept locals; s1-s2 do not run again and their effects " ++
        "stay. Repeat s2 in the code when it checks the fix.";
    const check = [_]Call{
        .{ .name = "check", .args = "{\"paths\":[\"src\"]}", .text = stop, .failed = true },
    };
    var texts = [_][]const u8{stop};
    const line = try guide.turn(
        arena.allocator(),
        .{ .io = io, .cwd = cwd, .revert = true, .results = &texts },
        &check,
        false,
    );
    try testing.expectEqualStrings(
        PREFIX ++ "The verification failed at src/a.zig:2 after the edits of src/a.zig.",
        line,
    );
    try testing.expect(
        std.mem.find(u8, texts[0], "the failed check at s2 stopped it before s3") != null,
    );
    try testing.expect(std.mem.endsWith(u8, texts[0], "\nresume{run=\"r1\", code=[[do\nlocal m " ++
        "= mark{}\nedit{path=\"src/a.zig\", lines={2, 2}, replace=[=[<the " ++
        "fix>]=]}\nlocal c = check{paths={\"src\"}}\nif not c.ok then text(c); " ++
        "text(read{path=\"src/a.zig\", lines={1, 11}}); revert(m); return " ++
        "end\nend]]}"));
}

test "guide: without composite piece alone the loose line keeps the why clause; resume line stays" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const a = 1;\nconst b = x;\n" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    guide.pieces = outcome_pieces.DEFAULT.differenceWith(.initOne(.composite));
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }};
    _ = try guide.turn(arena.allocator(), .{ .io = io, .cwd = cwd }, &edit, false);
    const stop = "src/a.zig:2:1: error: x\n" ++
        "resume: run r1 kept (s2's outcome stopped it before s3).";
    const check = [_]Call{.{
        .name = "check",
        .args = "{\"paths\":[\"src\"]}",
        .text = stop,
        .failed = true,
    }};
    var texts = [_][]const u8{stop};
    const context: Context = .{ .io = io, .cwd = cwd, .revert = true, .results = &texts };
    // A new request: its first line holds the why paragraph.
    guide.request();
    const line = try guide.turn(arena.allocator(), context, &check, false);
    const head = PREFIX ++ "The verification failed at src/a.zig:2 " ++
        "after the edits of src/a.zig. Next, one call: fix";
    try testing.expectStringStartsWith(line, head);
    try testing.expectStringEndsWith(line, phase_module.WHY ++ phase_module.WHY_EXPECT ++ ".");
    try testing.expectEqualStrings(stop, texts[0]);
}

test "guide: without composite and expect the loose line drops why clause; without guide: none" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"/p/src/a.zig\"}" }};
    const check = [_]Call{.{
        .name = "check",
        .args = "{\"paths\":[\"src\"]}",
        .text = "src/a.zig:2:1: error: x",
        .failed = true,
    }};
    const context: Context = .{ .io = testing.io, .cwd = "/p", .revert = true };
    var loose: Guide = .init(testing.allocator);
    defer loose.deinit();
    loose.pieces = outcome_pieces.DEFAULT.differenceWith(.initMany(&.{ .composite, .expect }));
    _ = try loose.turn(arena.allocator(), context, &edit, false);
    loose.request();
    const line = try loose.turn(arena.allocator(), context, &check, false);
    const head = PREFIX ++ "The verification failed after the edits of src/a.zig. " ++
        "Next, one call: fix from this output,";
    try testing.expectStringStartsWith(line, head);
    try testing.expectStringEndsWith(line, phase_module.WHY ++ ".");
    var off: Guide = .init(testing.allocator);
    defer off.deinit();
    off.pieces = .empty;
    try testing.expectEqualStrings("", try off.turn(arena.allocator(), context, &edit, false));
    try testing.expectEqualStrings("", try off.turn(arena.allocator(), context, &check, false));
    // The effort escalation still reads the batch.
    try testing.expectEqual(effort_escalate.Outcome.failed, off.outcome);
}

// Reference tests of the phase guide: the fixtures and expected strings of the reference's guide
// tests, each named by its file and line.

/// A test batch's guide line without its prefix (and without a context block before it).
fn gc_line(line_in: []const u8) []const u8 {
    var line = line_in;
    if (std.mem.startsWith(u8, line, "[ymir context]")) {
        if (std.mem.find(u8, line, "\n" ++ PREFIX)) |at| line = line[at + 1 ..];
    }
    return if (std.mem.startsWith(u8, line, PREFIX)) line[PREFIX.len..] else line;
}

/// One codemode call `{"code":"check"}` with these nested calls; its guide line without the
/// prefix.
fn gc_batch(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    nested: []const Call,
) error{OutOfMemory}![]const u8 {
    var texts = [_][]const u8{""};
    var with = context;
    with.results = &texts;
    const batch = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"check\"}",
        .nested = nested,
    }};
    return gc_line(try guide.turn(arena, with, &batch, false));
}

/// The head of a guide line: the phase TEXT it starts with, or the line.
fn gc_head(line: []const u8) []const u8 {
    for (std.enums.values(phase_module.Phase)) |phase| {
        const head = phase_module.TEXT.get(phase);
        if (head.len > 0 and std.mem.startsWith(u8, line, head)) return head;
    }
    return line;
}

fn gc_fixture(tmp: *testing.TmpDir, with_checks: bool) !void {
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/a.odin",
        .data = "package a\n\nx := old_name(1)\n\n\n\ny := other(2)\n\nz := 3\n",
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a_test.odin", .data = "package a\n" });
    if (with_checks) {
        try tmp.dir.createDirPath(testing.io, ".ymir");
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = ".ymir/checks.json",
            .data = "{\"runners\":[]}",
        });
    }
}

/// A guide with these pieces; its context in `cwd` (mark{} and revert(m) with the composites).
fn gc_guide(pieces: outcome_pieces.Pieces) Guide {
    var guide: Guide = .init(testing.allocator);
    guide.pieces = pieces;
    return guide;
}

fn gc_context(cwd: []const u8, pieces: outcome_pieces.Pieces) Context {
    return .{ .io = testing.io, .cwd = cwd, .revert = outcome_pieces.revert_on(pieces) };
}

const GC_EDIT: Call = .{ .name = "edit", .args = "{\"path\":\"src/a.odin\"}" };
const GC_EDIT_TEST: Call = .{ .name = "edit", .args = "{\"path\":\"src/a_test.odin\"}" };
const GC_WHY = "\n" ++ phase_module.WHY ++ phase_module.WHY_EXPECT ++ ".";
const GC_C1 = composite_module.TEXT.get(.c1);
const GC_C4 = composite_module.TEXT.get(.c4);
const GC_C7 = composite_module.TEXT.get(.c7);
const GC_C9 = composite_module.TEXT.get(.c9);

fn gc_check(arena: Allocator, line: u32) error{OutOfMemory}!Call {
    if (line == 0) return .{ .name = "check", .args = "{\"paths\":[\"src\"]}", .text = "clean" };
    return .{
        .name = "check",
        .args = "{\"paths\":[\"src\"]}",
        .text = try arena.print("src/a.odin:{d}:5: error: x", .{line}),
        .failed = true,
    };
}

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "guide: a script's nested edit counts in its batch; a declared run is done when it names ." {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{\"runners\":[]}",
    });
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initOne(.guide);
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    try testing.expect(guide.pieces.contains(.guide));
    try guide.begin(testing.io, cwd);
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"a.txt\"}" }};
    const calls = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"edit{}\"}",
        .nested = &edit,
    }};
    const line = try guide.turn(arena, context, &calls, false);
    // The line held the why paragraph; the state line without that mark holds it too.
    guide.request();
    try testing.expectEqualStrings(
        try arena.print("{s}{s}", .{ PREFIX, try guide.phase.line(arena, "") }),
        line,
    );
    try testing.expect(guide.phase.phase == .changed);
    // tests{} is test_run's command, the bash run, test_run's parse: without a done key, a
    // declared runner's pass is done when its command names the changed file's folder (a.txt:
    // ".")
    for ([_][]const u8{ "./test.sh p", "./test.sh ." }, 0..) |cmd, k| {
        const nested = [_]Call{
            .{ .name = "test_run", .args = "{}" },
            .{ .name = "bash", .args = try arena.print("{{\"command\":\"{s}\"}}", .{cmd}) },
            .{ .name = "test_run", .args = "{}" },
        };
        const run = [_]Call{.{
            .name = "codemode",
            .args = "{\"code\":\"tests{packages={'p'}}\"}",
            .nested = &nested,
        }};
        const want = phase_module.TEXT.get(if (k == 0) .checked else .done);
        const got = try guide.turn(arena, context, &run, false);
        try testing.expectEqualStrings(want, gc_head(gc_line(got)));
    }
}

/// One codemode call with this code and these nested calls; the head of its guide line.
fn gate_batch(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    code: []const u8,
    nested: []const Call,
) error{OutOfMemory}![]const u8 {
    const args = try arena.print("{{\"code\":\"{s}\"}}", .{code});
    const batch = [_]Call{.{ .name = "codemode", .args = args, .nested = nested }};
    return gc_head(gc_line(try guide.turn(arena, context, &batch, false)));
}

test "guide: a gate seen ended with exit 0 is done; a running one verifies nothing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try tmp.dir.createDirPath(io, ".ymir");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{\"runners\":[],\"gate\":[\"make\"]}",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try test_git(io, cwd, &.{ "init", "-q" });
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-qm", "a" });
    const pieces: outcome_pieces.Pieces = .initOne(.guide);
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    try guide.begin(io, cwd);
    const edit: Call = .{ .name = "edit", .args = "{\"path\":\"a.txt\"}" };
    const start: Call = .{
        .name = "bash",
        .args = "{\"command\":\"echo '@@ymir-gate 1 command - make'\",\"background\":true}",
    };
    const wait = "{\"job\":\"j1\",\"wait\":120}";
    const running: Call = .{
        .name = "bash",
        .args = wait,
        .text = "[job j1 · running · 3 s · whole output: /x]\n",
    };
    const ended: Call = .{
        .name = "bash",
        .args = wait,
        .text = "[job j1 · exit 0 · 9 s · whole output: /x]\n",
    };
    const failed: Call = .{
        .name = "bash",
        .args = wait,
        .text = "[job j1 · exit 2 · 9 s · whole output: /x]\n",
        .failed = true,
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "uno\n" });
    const text = phase_module.TEXT;
    // Still running: no verification.
    try testing.expectEqualStrings(text.get(.changed), try gate_batch(
        &guide,
        arena,
        context,
        "edit{}; gate{}",
        &.{ edit, start, running },
    ));
    try testing.expectEqualStrings(
        text.get(.failed),
        try gate_batch(&guide, arena, context, "gate{job='j1'}", &.{failed}),
    );
    // The gate's build output.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.out", .data = "built\n" });
    try testing.expectEqualStrings(
        text.get(.done),
        try gate_batch(&guide, arena, context, "gate{job='j1'}", &.{ended}),
    );
    try testing.expect(guide.phase.all_verified);
    // The next edit: only its file is changed since the last verification.
    const testdata: Call = .{ .name = "edit", .args = "{\"path\":\"src/p/testdata/x.txt\"}" };
    try testing.expectEqualStrings(
        text.get(.changed),
        try gate_batch(&guide, arena, context, "edit{}", &.{testdata}),
    );
    try testing.expectEqual(1, guide.phase.changed.items.len);
    try testing.expectEqualStrings("src/p/testdata/x.txt", guide.phase.changed.items[0]);
    try testing.expect(!guide.phase.unknown);
    // A package's declared run covers its testdata.
    try testing.expect(guide.phase.covers("./test.sh src/p"));
    try testing.expect(!guide.phase.covers("./test.sh src/q"));
}

test "guide: a background start verifies nothing; its job seen ended with exit 0 does" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const doc_check: Context = .{
        .io = testing.io,
        .answer = &.{"Done when: `zig build doc_check`"},
    };
    const edit_doc: Call = .{ .name = "edit", .args = "{\"path\":\"docs/how-ymir-works.md\"}" };
    const start: Call = .{
        .name = "bash",
        .args = "{\"command\":\"zig build doc_check\",\"background\":true}",
        .text = "started background job b1 (pid 7); its output goes to /x\n",
    };
    const look = "{\"job\":\"b1\",\"wait\":60}";
    const running: Call = .{
        .name = "bash",
        .args = look,
        .text = "[job b1 · running · 3 s · whole output: /x]\n",
    };
    const ended: Call = .{
        .name = "bash",
        .args = look,
        .text = "[job b1 · exit 0 · 9 s · whole output: /x]\n",
    };
    const text = phase_module.TEXT;
    // The start and a look at the running job: no verification yet.
    try testing.expectEqualStrings(text.get(.changed), gc_head(gc_line(
        try turn_batch(&guide, &arena, doc_check, &.{script_of(&.{ edit_doc, start })}),
    )));
    _ = try turn_batch(&guide, &arena, doc_check, &.{script_of(&.{running})});
    try testing.expectEqual(.changed, guide.phase.phase);
    // A look at a job this session did not start verifies nothing.
    var other = ended;
    other.args = "{\"job\":\"b9\",\"wait\":60}";
    other.text = "[job b9 · exit 0 · 9 s · whole output: /x]\n";
    _ = try turn_batch(&guide, &arena, doc_check, &.{script_of(&.{other})});
    try testing.expectEqual(.changed, guide.phase.phase);
    try testing.expectEqualStrings(PREFIX ++ "Done: zig build doc_check passed after the last " ++
        "edit of docs/how-ymir-works.md. Next: the steps the request still asks for, then " ++
        "answer; a wider run repeats a passed check and costs a round trip.", try turn_batch(
        &guide,
        &arena,
        doc_check,
        &.{script_of(&.{ended})},
    ));
    const check: Context = .{ .io = testing.io, .answer = &.{"Done when: `zig build check`"} };
    // An edit of another file and the check's background start: changed, the edit named.
    const edit_actor: Call = .{ .name = "edit", .args = "{\"path\":\"src/actor.zig\"}" };
    var start_check = start;
    start_check.args = "{\"command\":\"zig build check\",\"background\":true}";
    start_check.text = "started background job b2 (pid 8); its output goes to /y\n";
    const changed = try turn_batch(&guide, &arena, check, &.{
        script_of(&.{ edit_actor, start_check }),
    });
    try testing.expectEqualStrings(text.get(.changed), gc_head(gc_line(changed)));
    try expect_hint_fragment("src/actor.zig", changed);
    // A foreground command that its limit made a job: no verification either.
    const promoted: Call = .{
        .name = "bash",
        .args = "{\"command\":\"zig build check\"}",
        .text = "running after 120 s: job b3, 40 lines; the last: building\n",
    };
    _ = try turn_batch(&guide, &arena, check, &.{script_of(&.{promoted})});
    try testing.expectEqual(.changed, guide.phase.phase);
    var ended_check = ended;
    ended_check.args = "{\"job\":\"b2\",\"wait\":60}";
    ended_check.text = "[job b2 · exit 0 · 9 s · whole output: /y]\n";
    try testing.expectEqualStrings(PREFIX ++ "Done: zig build check passed after the last edit " ++
        "of src/actor.zig and 1 more. Next: the steps the request still asks for, then answer; " ++
        "a wider run repeats a passed check and costs a round trip.", try turn_batch(
        &guide,
        &arena,
        check,
        &.{script_of(&.{ended_check})},
    ));
    // A job started before an edit: its pass says nothing of the edit.
    var start_old = start_check;
    start_old.text = "started background job b4 (pid 9); its output goes to /z\n";
    _ = try turn_batch(&guide, &arena, check, &.{script_of(&.{start_old})});
    _ = try turn_batch(&guide, &arena, check, &.{script_of(&.{edit_doc})});
    var ended_old = ended;
    ended_old.args = "{\"job\":\"b4\",\"wait\":60}";
    ended_old.text = "[job b4 · exit 0 · 9 s · whole output: /z]\n";
    _ = try turn_batch(&guide, &arena, check, &.{script_of(&.{ended_old})});
    try testing.expectEqual(.changed, guide.phase.phase);
}

test "guide: no tests nudge when every changed file is a doc" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const edit_doc: Call = .{ .name = "edit", .args = "{\"path\":\"docs/a.md\"}" };
    try testing.expectEqualStrings(PREFIX ++ "Changed since the last verification: docs/a.md. " ++
        "Every changed file is a doc: no tests to run. If the request names a check for them, " ++
        "run it once; else answer.", try turn_batch(
        &guide,
        &arena,
        context,
        &.{script_of(&.{edit_doc})},
    ));
    // A passing compile check after a doc edit: no C7 tests call.
    const check: Call = .{ .name = "check", .args = "{\"paths\":[\"docs\"]}" };
    const after_check = try turn_batch(&guide, &arena, context, &.{script_of(&.{check})});
    try testing.expect(std.mem.find(u8, after_check, "tests{") == null);
    try testing.expect(std.mem.find(u8, after_check, "steps{") == null);
    // A source file among the changes: the tests are due again.
    const edit_src: Call = .{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" };
    try expect_hint_fragment(
        "src/a.zig. Next, one call that verifies and reads a failure in the same script:",
        try turn_batch(&guide, &arena, context, &.{script_of(&.{edit_src})}),
    );
}

test "guide: the line after a change holds the filled one-call template; guide off: no line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var guide = gc_guide(.empty);
    defer guide.deinit();
    const script = "{\"code\":\"edit{}\"}";
    const plain = [_]Call{.{ .name = "codemode", .args = script }};
    // The piece off: no line.
    try testing.expectEqualStrings(
        "",
        try guide.turn(arena, gc_context(cwd, .empty), &plain, false),
    );
    try testing.expect(!guide.mutated);
    const tpl: outcome_pieces.Pieces = .initMany(&.{ .guide, .tpl });
    guide.pieces = tpl;
    try guide.begin(testing.io, cwd);
    // The first firing.
    try testing.expectEqualStrings(
        PREFIX ++ comptime phase_module.TEXT.get(.explore),
        try guide.turn(arena, gc_context(cwd, tpl), &plain, false),
    );
    const edit_a = [_]Call{.{ .name = "edit", .args = "{\"path\":\"a.txt\"}" }};
    var line = try guide.turn(arena, gc_context(cwd, tpl), &.{.{
        .name = "codemode",
        .args = script,
        .nested = &edit_a,
    }}, false);
    try testing.expectStringStartsWith(line, PREFIX ++
        "Changed since the last verification: a.txt. Next, one call");
    try testing.expect(has(
        line,
        "\nlocal r = steps{{\"tests\", \"<the project's test command>\"}}" ++
            "\nif not r.ok then text(r); text(read{path=\"a.txt\", " ++
            "lines={<first failing line - 5>, <first failing line + 5>}}) end\n",
    ));
    try testing.expect(has(line, phase_module.WHY ++ ".") and !has(line, phase_module.WHY_EXPECT));
    const full: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    guide.pieces = full;
    const edit_b = [_]Call{.{ .name = "edit", .args = "{\"path\":\"b.txt\"}" }};
    line = try guide.turn(arena, gc_context(cwd, full), &.{.{
        .name = "codemode",
        .args = script,
        .nested = &edit_b,
    }}, false);
    try testing.expectStringStartsWith(line, PREFIX ++
        "Changed since the last verification: a.txt, b.txt.");
    // The why paragraph went out with the first line of this request: not again.
    try testing.expect(!has(line, phase_module.WHY));
    // A new request says it again.
    guide.request();
    const edit_c = [_]Call{.{ .name = "edit", .args = "{\"path\":\"c.txt\"}" }};
    line = try guide.turn(arena, gc_context(cwd, full), &.{.{
        .name = "codemode",
        .args = script,
        .nested = &edit_c,
    }}, false);
    try testing.expect(has(line, phase_module.WHY ++ phase_module.WHY_EXPECT ++ "."));
}

test "guide: C1 at a failed compile check, once per check; the same place again is the hard step" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, false);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    var line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, try gc_check(arena, 3) });
    try testing.expectEqualStrings("The verification failed at src/a.odin:3 after the edits of " ++
        "src/a.odin. " ++ GC_C1 ++ "\nlocal p = \"src/a.odin\"\nlocal m = mark{}\n" ++
        "edit{path=p, lines={3, 3}, replace=[=[<the fix>]=]}\n" ++
        "local c = check{paths={\"src\"}}\nif not c.ok then text(c); " ++
        "text(read{path=p, lines={1, 11}}); revert(m) return end\n" ++
        "local r = steps{{\"tests\", \"<the project's test command>\"}}\n" ++
        "if not r.ok then text(r) end" ++ GC_WHY, line);
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, try gc_check(arena, 7) });
    try testing.expect(has(line, "fix from this output") and !has(line, GC_C1) and
        !has(line, GC_C4));
    // The same place again.
    try testing.expectEqualStrings(
        phase_module.TEXT.get(.hard),
        try gc_batch(&guide, arena, context, &.{ GC_EDIT, try gc_check(arena, 7) }),
    );
    try testing.expectEqual(1, guide.phase.shown.items.len);
    // Composite off: the loose line.
    const loose = outcome_pieces.DEFAULT.differenceWith(.initOne(.composite));
    var off = gc_guide(loose);
    defer off.deinit();
    line = try gc_batch(&off, arena, gc_context(cwd, loose), &.{ GC_EDIT, try gc_check(arena, 3) });
    try testing.expect(has(line, "fix from this output") and !has(line, GC_C1));
    try testing.expectEqual(0, off.phase.shown.items.len);
}

test "guide: C1 fills one positional edits entry per failing line of the file the check names" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, false);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/b.odin",
        .data = "package a\n\nw := 1\n",
    });
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .near, .composite });
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const failed: Call = .{
        .name = "check",
        .args = "{\"paths\":[\"src\"]}",
        .text = "src/a.odin:3:5: error: x\nsrc/a.odin:3:9: error: x2\nsrc/b.odin:3:1: error: w\n" ++
            "src/a.odin:9:1: error: z\n\nSource at the failures:\nsrc/a.odin:5-9\n     5\t\n",
        .failed = true,
    };
    const line = try gc_batch(&guide, arena, gc_context(cwd, pieces), &.{ GC_EDIT, failed });
    try testing.expectEqualStrings("The verification failed at src/a.odin:3 after the edits of " ++
        "src/a.odin. " ++ GC_C1 ++ "\nlocal p = \"src/a.odin\"\nlocal m = mark{}\n" ++
        "edit{path=p, edits={\n" ++
        "  {lines={3, 3}, replace=[=[<the fix>]=]},\n" ++
        "  {lines={9, 9}, replace=[=[<the fix>]=]}}}\n" ++
        "local c = check{paths={\"src\"}}\nif not c.ok then text(c); " ++
        "text(read{path=p, lines={1, 14}}); revert(m) return end\n" ++
        "local r = steps{{\"tests\", \"<the project's test command>\"}}\n" ++
        "if not r.ok then text(r) end" ++ GC_WHY, line);
    try testing.expectEqualStrings("src/a.odin:3\nsrc/a.odin:9", guide.phase.fail_locs);
}

test "guide: C7 after a passing check when no edit is pending, once a session; after done's line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, true);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    const context = gc_context(cwd, pieces);
    const verifies = "Next, one call that verifies";
    var guide = gc_guide(pieces);
    defer guide.deinit();
    var line = try gc_batch(&guide, arena, context, &.{GC_EDIT});
    try testing.expect(has(line, verifies) and !has(line, GC_C9));
    try guide.phase.set(&guide.phase.done_call, "tests{packages={\"src\"}, names={\"test_x\"}}");
    // Mid-implementation: the batch edited a code file.
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, try gc_check(arena, 0) });
    try testing.expect(guide.phase.signal == .compile_pass and has(line, verifies) and
        !has(line, GC_C7));
    // A check-only batch after the edits; the first line of the request held the why paragraph.
    line = try gc_batch(&guide, arena, context, &.{try gc_check(arena, 0)});
    try testing.expectEqualStrings("Changed since the last verification: src/a.odin. " ++ GC_C7 ++
        "\nlocal r = tests{packages={\"src\"}, names={\"test_x\"}}\ntext(r)\n" ++
        "if r.ok then text(tests{packages={\"src\"}}) end", line);
    line = try gc_batch(&guide, arena, context, &.{try gc_check(arena, 0)});
    try testing.expect(has(line, verifies) and !has(line, GC_C7));
    // Another check.
    const lib: Call = .{ .name = "check", .args = "{\"paths\":[\"lib\"]}", .text = "clean" };
    line = try gc_batch(&guide, arena, context, &.{lib});
    try testing.expect(guide.phase.signal == .compile_pass and !has(line, GC_C7));
    // An edit of a test file with the check: C7 in the same batch; the named tests run the
    // changed package whole: no wider step.
    var whole = gc_guide(pieces);
    defer whole.deinit();
    try whole.phase.set(&whole.phase.done_call, "tests{packages={\"src\", \"lib\"}}");
    line = try gc_batch(&whole, arena, context, &.{ GC_EDIT_TEST, try gc_check(arena, 0) });
    try testing.expectStringEndsWith(line, "\nlocal r = tests{packages={\"src\", \"lib\"}}\n" ++
        "text(r)" ++ GC_WHY);
    // The done key is the check: the done line, then C7.
    var done = gc_guide(pieces);
    defer done.deinit();
    try done.phase.set(&done.phase.done_key, "check");
    try done.phase.set(&done.phase.done_call, "check{paths={\"src\"}}");
    line = try gc_batch(&done, arena, context, &.{ GC_EDIT, try gc_check(arena, 0) });
    try testing.expectEqual(phase_module.Phase.done, done.phase.phase);
    try testing.expectEqualStrings("Done: check{paths={\"src\"}} passed after the last edit of " ++
        "src/a.odin. Next: the steps the request still asks for, then answer; a wider run " ++
        "repeats a passed check and costs a round trip.\n" ++ GC_C7 ++
        "\nlocal r = tests{<the tests that cover the changed files>}\ntext(r)\n" ++
        "if r.ok then text(tests{packages={\"src\"}}) end", line);
}

test "guide: C7 is held while the plan has an open edit step and comes after the last one" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, true);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    var context = gc_context(cwd, pieces);
    context.plan = 7;
    context.edit_steps = 2;
    const verifies = "Next, one call that verifies";
    var guide = gc_guide(pieces);
    defer guide.deinit();
    var line = try gc_batch(&guide, arena, context, &.{GC_EDIT});
    try testing.expect(has(line, verifies));
    try guide.phase.set(&guide.phase.done_call, "tests{packages={\"src\"}, names={\"test_x\"}}");
    // The check passed in the first of two edit steps: the next step edits again.
    line = try gc_batch(&guide, arena, context, &.{try gc_check(arena, 0)});
    try testing.expect(guide.phase.signal == .compile_pass and has(line, verifies) and
        !has(line, GC_C7));
    // The first step ended; the check passed in the second, which is open.
    context.edit_steps = 1;
    line = try gc_batch(&guide, arena, context, &.{try gc_check(arena, 0)});
    try testing.expect(guide.phase.signal == .compile_pass and !has(line, GC_C7));
    // The last edit step ended: the held C7 comes with the next pass.
    context.edit_steps = 0;
    line = try gc_batch(&guide, arena, context, &.{try gc_check(arena, 0)});
    try testing.expectEqualStrings("Changed since the last verification: src/a.odin. " ++ GC_C7 ++
        "\nlocal r = tests{packages={\"src\"}, names={\"test_x\"}}\ntext(r)\n" ++
        "if r.ok then text(tests{packages={\"src\"}}) end", line);
    line = try gc_batch(&guide, arena, context, &.{try gc_check(arena, 0)});
    try testing.expect(!has(line, GC_C7));
}

test "guide: C9 when every changed file is a test file and no tests ran; once; with expect only" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, true);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    const context = gc_context(cwd, pieces);
    var guide = gc_guide(pieces);
    defer guide.deinit();
    var line = try gc_batch(&guide, arena, context, &.{GC_EDIT_TEST});
    try testing.expectEqualStrings("Changed since the last verification: src/a_test.odin. " ++
        GC_C9 ++ "\ntests{packages={\"src\"}, names={\"<the new test>\"}, expect=\"fail\"}\n" ++
        "edit{path=\"<the file with the bug>\", lines={<first>, <last>}, " ++
        "replace=[=[<the fix>]=]}\ntext(tests{packages={\"src\"}, names={\"<the new test>\"}})" ++
        GC_WHY, line);
    line = try gc_batch(&guide, arena, context, &.{GC_EDIT_TEST});
    try testing.expect(has(line, "Next, one call that verifies") and !has(line, GC_C9));
    var named = gc_guide(pieces);
    defer named.deinit();
    try named.phase.set(&named.phase.done_call, "tests{packages={\"src\"}, names={\"test_new\"}}");
    line = try gc_batch(&named, arena, context, &.{GC_EDIT_TEST});
    try testing.expect(has(line, "\ntests{packages={\"src\"}, names={\"test_new\"}, " ++
        "expect=\"fail\"}\n") and has(line, "\ntext(tests{packages={\"src\"}, " ++
        "names={\"test_new\"}})\n"));
    // Expect off.
    const no_expect: outcome_pieces.Pieces = .initMany(&.{ .guide, .composite });
    var bare = gc_guide(no_expect);
    defer bare.deinit();
    line = try gc_batch(&bare, arena, gc_context(cwd, no_expect), &.{GC_EDIT_TEST});
    try testing.expect(!has(line, GC_C9));
    // A non-test file changed.
    var mixed = gc_guide(pieces);
    defer mixed.deinit();
    line = try gc_batch(&mixed, arena, context, &.{ GC_EDIT, GC_EDIT_TEST });
    try testing.expect(!has(line, GC_C9));
    for ([_][]const u8{
        "src/a_test.odin",
        "test_a.py",
        "a.test.ts",
        "tests/x.c",
        "src/spec/x.rb",
    }) |path|
        try testing.expect(test_file(path));
    for ([_][]const u8{ "src/a.odin", "src/latest.go", "contest/a.c" }) |path|
        try testing.expect(!test_file(path));
}

test "guide: C1 in a kept run's resume line; the guide line is its head alone; resume off: C1" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, false);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const report = "check failed\nresume: run r2 kept (s2's outcome stopped it before s3). If a " ++
        "fix lets s3-s4 run unchanged: one call resume{run=\"r2\", code=[[...]]} runs your " ++
        "code, then s3-s4 with the kept locals; s1-s2 do not run again and their effects stay. " ++
        "Repeat s2 in the code when it checks the fix. If s3-s4 must change, send a whole " ++
        "script that does not repeat s1-s2. A script that only reads keeps the run; one with " ++
        "effects drops it.\nresume{run=\"r2\", code=[[check{paths={\"src\"}}]]}\nnot_run[2]";
    for ([_]bool{ true, false }) |on| {
        const base: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
        const pieces = if (on) base.unionWith(.initOne(.@"resume")) else base;
        var guide = gc_guide(pieces);
        defer guide.deinit();
        var texts = [_][]const u8{report};
        var context = gc_context(cwd, pieces);
        context.results = &texts;
        const nested = [_]Call{ GC_EDIT, try gc_check(arena, 3) };
        const line = try guide.turn(arena, context, &.{.{
            .name = "codemode",
            .args = "{\"code\":\"check\"}",
            .nested = &nested,
        }}, false);
        try testing.expectEqual(1, guide.phase.shown.items.len);
        if (!on) {
            try testing.expect(has(line, GC_C1));
            try testing.expectEqualStrings(report, texts[0]);
            continue;
        }
        try testing.expectEqualStrings(PREFIX ++ "The verification failed at src/a.odin:3 after " ++
            "the edits of src/a.odin.", line);
        try testing.expect(has(texts[0], "resume: run r2 kept (the failed check at s2 stopped " ++
            "it before s3). If the fix changes only the lines the check names:"));
        try testing.expect(has(texts[0], "\nresume{run=\"r2\", code=[[do\nlocal m = mark{}\n" ++
            "edit{path=\"src/a.odin\", lines={3, 3}, " ++
            "replace=[=[<the fix>]=]}\nlocal c = check{paths={\"src\"}}\n" ++
            "if not c.ok then text(c); text(read{path=\"src/a.odin\", lines={1, " ++
            "11}}); revert(m); return end\nend]]}\nnot_run[2]"));
        try testing.expect(!has(texts[0], "Repeat s2"));
    }
}

/// tests{} in the reference record: test_run's command action, the bash run, test_run's parse
/// action with the report.
fn gc_run(arena: Allocator, name: []const u8, at: u32, outside: bool) error{OutOfMemory}![3]Call {
    const frames = if (outside)
        "[{\"path\":\"src/a_test.odin\",\"line\":12,\"symbol\":\"test_x\"}," ++
            "{\"path\":\"src/a.odin\",\"line\":3,\"symbol\":\"old_name\"}]"
    else
        "[{\"path\":\"src/a_test.odin\",\"line\":12,\"symbol\":\"test_y\"}]";
    return .{ .{
        .name = "test_run",
        .args = try arena.print("{{\"action\":\"command\",\"kind\":\"tests\",\"args\":[\"src\"]," ++
            "\"names\":[\"{s}\"]}}", .{name}),
        .text = "{}",
    }, .{
        .name = "bash",
        .args = try arena.print("{{\"command\":\"./test.sh src {s}\"}}", .{name}),
        .text = try arena.print("src/a.odin:{d}: FAIL", .{at}),
        .failed = true,
    }, .{
        .name = "test_run",
        .args = "{\"action\":\"parse\",\"kind\":\"tests\",\"log\":\"l\"}",
        .text = try arena.print(
            "{{\"ok\":false,\"failures\":[{{\"name\":\"a.{s}\"," ++
                "\"pkg\":\"a\",\"path\":\"src/a_test.odin\",\"line\":12,\"frames\":{s}}}]}}",
            .{ name, frames },
        ),
    } };
}

test "guide: C2 at a failed test; C4 when the same test fails again after a fix in the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, true);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    var x = try gc_run(arena, "test_x", 3, true);
    var line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, x[0], x[1], x[2] });
    try testing.expectEqualStrings("The verification failed at src/a.odin:3 after the edits of " ++
        "src/a.odin. " ++ (comptime composite_module.TEXT.get(.c2)) ++
        "\ntext(read{path=\"src/a_test.odin\", lines={7, 17}})\n" ++
        "text(read{path=\"src/a.odin\", symbol=\"old_" ++
        "name\"})\ntext(grep{pattern=[=[<the asserted name>]=], path=\"src\", context=3})" ++
        GC_WHY, line);
    try testing.expectEqualStrings(
        "tests{packages={\"src\"}, names={\"test_x\"}}",
        guide.phase.tests_call,
    );
    // The same test after a fix, at another line of the file; the why paragraph is not said again.
    x = try gc_run(arena, "test_x", 7, true);
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, x[0], x[1], x[2] });
    try testing.expectEqualStrings("The verification failed at src/a.odin:7 after the edits of " ++
        "src/a.odin. " ++ GC_C4 ++ "\nlocal p, span = \"src/a.odin\", " ++
        "{<first>, <last>}\nfor i, fix in ipairs{[=[<fix A>]=], [=[<fix B>]=]} do\n" ++
        "  local m = mark{}\n  " ++
        "edit{path=p, lines=span, replace=fix}\n  local r = tests{packages={\"src\"}, " ++
        "names={\"test_x\"}}\n  if r.ok then text(\"kept fix \" .. i) break end\n  text(r); " ++
        "revert(m)\nend", line);
    // C4 shown for this file, C2 for this test: the loose line.
    x = try gc_run(arena, "test_x", 9, true);
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, x[0], x[1], x[2] });
    const c2 = composite_module.TEXT.get(.c2);
    try testing.expect(has(line, "fix from this output") and !has(line, c2) and !has(line, GC_C4));
    // Every frame in the test file.
    const y = try gc_run(arena, "test_y", 3, false);
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, y[0], y[1], y[2] });
    try testing.expect(has(line, "fix from this output") and !has(line, c2));
    try testing.expectEqual(2, guide.phase.shown.items.len);
}

test "guide: a passed check, then a tests{} report that failed: the latest verification failed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, true);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    const cmd: Call = .{
        .name = "test_run",
        .args = "{\"action\":\"command\",\"kind\":\"tests\",\"args\":[\"src\"]," ++
            "\"names\":[\"test_x\"]}",
        .text = "{}",
    };
    const run: Call = .{
        .name = "bash",
        .args = "{\"command\":\"./test.sh src test_x\"}",
        .text = "FAIL",
    };
    var rep: Call = .{
        .name = "test_run",
        .args = "{\"action\":\"parse\",\"kind\":\"tests\",\"log\":\"l\"}",
        .text = "{\"ok\":false,\"failures\":[{\"name\":\"a.test_x\",\"pkg\":\"a\"," ++
            "\"path\":\"src/a_test.odin\",\"line\":12}]}",
    };
    const check = try gc_check(arena, 0);
    var line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, check, cmd, run, rep });
    try testing.expectEqual(phase_module.Phase.failed, guide.phase.phase);
    const text = phase_module.TEXT;
    try testing.expect(std.mem.startsWith(u8, line, text.get(.failed)) and
        !has(line, text.get(.checked)));
    // The same run passes: the latest result again.
    rep.text = "{\"ok\":true}";
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, check, cmd, run, rep });
    try testing.expect(guide.phase.phase == .checked or guide.phase.phase == .done);
}

test "guide single_read: fires once per session after two read-only scripts with combined call" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const context: Context = .{ .io = testing.io };
    const read_a: Call = .{ .name = "read", .args = "{\"path\":\"src/a.zig\"}", .text = "a" };
    const read_b: Call = .{ .name = "read", .args = "{\"path\":\"src/b.zig\"}", .text = "b" };
    const grep_c: Call = .{ .name = "grep", .args = "{\"pattern\":\"foo\"}", .text = "0 hits" };

    // On by default: two consecutive read-only scripts fire once with combined call.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const first = try guide.turn(arena, context, &.{script_of(&.{read_a})}, false);
        try testing.expect(std.mem.find(u8, first, "The last 2 scripts") == null);
        // Mixed read + grep breaks the streak.
        const mixed = try guide.turn(arena, context, &.{script_of(&.{ read_a, grep_c })}, false);
        try testing.expect(std.mem.find(u8, mixed, "The last 2 scripts") == null);
        // Two consecutive read-only scripts fire with the combined script.
        _ = try guide.turn(arena, context, &.{script_of(&.{read_a})}, false);
        const fired = try guide.turn(arena, context, &.{script_of(&.{read_b})}, false);
        const head = PREFIX ++
            "The last 2 scripts only read files. Put every read you can name in one script; " ++
            "read{path={...}} returns each file whole up to 800 lines " ++
            "(44 KiB in total, 84 KiB from a 180K window):\n";
        try testing.expectEqualStrings(
            head ++ "text(read{path=\"src/a.zig\"}); text(read{path=\"src/b.zig\"})",
            fired,
        );
        // At most once per session.
        const third = try guide.turn(arena, context, &.{script_of(&.{read_a})}, false);
        try testing.expect(std.mem.find(u8, third, "The last 2 scripts") == null);
        const fourth = try guide.turn(arena, context, &.{script_of(&.{read_b})}, false);
        try testing.expect(std.mem.find(u8, fourth, "The last 2 scripts") == null);
    }

    // Same file with offset/limit ranges in consecutive scripts combines into lines={{a,b},{c,d}}.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const r1: Call = .{
            .name = "read",
            .args = "{\"path\":\"src/agent/adapter.odin\",\"offset\":1530,\"limit\":60}",
            .text = "x",
        };
        const r2: Call = .{
            .name = "read",
            .args = "{\"path\":\"src/agent/adapter.odin\",\"offset\":1589,\"limit\":14}",
            .text = "y",
        };
        _ = try guide.turn(arena, context, &.{script_of(&.{r1})}, false);
        const fired = try guide.turn(arena, context, &.{script_of(&.{r2})}, false);
        const head = PREFIX ++
            "The last 2 scripts only read files. Put every read you can name in one script; " ++
            "read{path={...}} returns each file whole up to 800 lines " ++
            "(44 KiB in total, 84 KiB from a 180K window):\n";
        try testing.expectEqualStrings(
            head ++ "text(read{path=\"src/agent/adapter.odin\", " ++
                "lines={{1530, 1589}, {1589, 1602}}})",
            fired,
        );
    }

    // Two multi-read scripts in a row also trigger and combine all named ranges.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const r1: Call = .{
            .name = "read",
            .args = "{\"path\":\"src/t.zig\",\"lines\":[[1,20],[40,60]]}",
            .text = "x",
        };
        const r2: Call = .{
            .name = "read",
            .args = "{\"path\":\"src/t.zig\",\"lines\":[70,90]}",
            .text = "y",
        };
        const r3: Call = .{
            .name = "read",
            .args = "{\"path\":\"src/u.zig\"}",
            .text = "z",
        };
        _ = try guide.turn(arena, context, &.{script_of(&.{r1})}, false);
        const fired = try guide.turn(arena, context, &.{script_of(&.{ r2, r3 })}, false);
        const head = PREFIX ++
            "The last 2 scripts only read files. Put every read you can name in one script; " ++
            "read{path={...}} returns each file whole up to 800 lines " ++
            "(44 KiB in total, 84 KiB from a 180K window):\n";
        try testing.expectEqualStrings(
            head ++ "text(read{path=\"src/t.zig\", lines={{1, 20}, {40, 60}, {70, 90}}}); " ++
                "text(read{path=\"src/u.zig\"})",
            fired,
        );
    }
}

test "guide sliced_read: fires once on 1st sliced read, skipped after whole read or edit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const context: Context = .{ .io = testing.io };

    const small_1: Call = .{
        .name = "read",
        .args = "{\"path\":\"src/small.zig\",\"offset\":1,\"limit\":80}",
        .text = "path: src/small.zig\nlines: 1-80 of 300\n",
    };
    const small_2: Call = .{
        .name = "read",
        .args = "{\"path\":\"src/small.zig\",\"lines\":[81,160]}",
        .text = "path: src/small.zig\nlines: 81-160 of 300\n",
    };
    const large_1: Call = .{
        .name = "read",
        .args = "{\"path\":\"src/large.zig\",\"lines\":[1,100]}",
        .text = "path: src/large.zig\nlines: 1-100 of 950\n",
    };
    const want = TEXT.get(.sliced_read);

    // 1. Files over 800 lines never trigger; 1st sliced read of <=800L fires once per session.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const r_l1 = try guide.turn(arena, context, &.{script_of(&.{large_1})}, false);
        try testing.expect(std.mem.find(u8, r_l1, want) == null);
        const fired = try guide.turn(arena, context, &.{script_of(&.{small_1})}, false);
        try testing.expectEqualStrings(try arena.print("{s}{s}", .{ PREFIX, want }), fired);
        const second = try guide.turn(arena, context, &.{script_of(&.{small_2})}, false);
        try testing.expect(std.mem.find(u8, second, want) == null);
    }

    // 2. Sliced re-read after a whole read does not fire.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const whole_small: Call = .{
            .name = "read",
            .args = "{\"path\":\"src/small.zig\"}",
            .text = "path: src/small.zig\nlines: 1-300 of 300\n",
        };
        _ = try guide.turn(arena, context, &.{script_of(&.{whole_small})}, false);
        const after_whole = try guide.turn(arena, context, &.{script_of(&.{small_1})}, false);
        try testing.expect(std.mem.find(u8, after_whole, want) == null);
    }

    // 3. Sliced tag-refresh read after an edit does not fire.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const edit_small: Call = .{
            .name = "edit",
            .args = "{\"path\":\"src/small.zig\",\"lines\":[10,12],\"replace\":\"x\"}",
            .text = "edited src/small.zig",
        };
        _ = try guide.turn(arena, context, &.{script_of(&.{edit_small})}, false);
        const after_edit = try guide.turn(arena, context, &.{script_of(&.{small_1})}, false);
        try testing.expect(std.mem.find(u8, after_edit, want) == null);
    }

    // 4. Batch whole read (rendered headers) marks included files whole; cut/omitted files do not.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const batch_read: Call = .{
            .name = "read",
            .args = "{\"path\":[\"src/small.zig\",\"src/cut.zig\",\"src/omitted.zig\"]}",
            .text = "=== src/small.zig (300 lines) ===\n1#aa\tfn a() void {}\n" ++
                "=== src/cut.zig (300 lines) ===\n1#bb\tfn b() void {}\n" ++
                "[truncated: src/cut.zig shows lines 1-100 of 300]\n" ++
                "[truncated batch read: showing 2 of 3 files within budget]\n",
        };
        _ = try guide.turn(arena, context, &.{script_of(&.{batch_read})}, false);
        const after_whole = try guide.turn(arena, context, &.{script_of(&.{small_1})}, false);
        try testing.expect(std.mem.find(u8, after_whole, want) == null);

        const cut_slice: Call = .{
            .name = "read",
            .args = "{\"path\":\"src/cut.zig\",\"lines\":[101,200]}",
            .text = "path: src/cut.zig\nlines: 101-200 of 300\n",
        };
        const after_cut = try guide.turn(arena, context, &.{script_of(&.{cut_slice})}, false);
        try testing.expectEqualStrings(try arena.print("{s}{s}", .{ PREFIX, want }), after_cut);
    }

    // A leading `./` in the header or the cut line names the same file.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const dotted: Call = .{
            .name = "read",
            .args = "{\"path\":[\"./src/small.zig\",\"./src/cut.zig\"]}",
            .text = "=== ./src/small.zig (300 lines) ===\n1#aa\tfn a() void {}\n" ++
                "=== ./src/cut.zig (300 lines) ===\n1#bb\tfn b() void {}\n" ++
                "[truncated: ./src/cut.zig shows lines 1-100 of 300]\n",
        };
        _ = try guide.turn(arena, context, &.{script_of(&.{dotted})}, false);
        const after_whole = try guide.turn(arena, context, &.{script_of(&.{small_1})}, false);
        try testing.expect(std.mem.find(u8, after_whole, want) == null);
        const cut_slice: Call = .{
            .name = "read",
            .args = "{\"path\":\"src/cut.zig\",\"lines\":[101,200]}",
            .text = "path: src/cut.zig\nlines: 101-200 of 300\n",
        };
        const after_cut = try guide.turn(arena, context, &.{script_of(&.{cut_slice})}, false);
        try testing.expectEqualStrings(try arena.print("{s}{s}", .{ PREFIX, want }), after_cut);
    }

    // 5. Batch JSON output respects per-item `more`, and empty nested text marks whole batch reads.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const json_batch: Call = .{
            .name = "read",
            .args = "{\"path\":[\"src/small.zig\",\"src/more.zig\"]}",
            .text = "{\"items\":[{\"path\":\"src/small.zig\",\"first\":1,\"last\":300," ++
                "\"total\":300,\"more\":false},{\"path\":\"src/more.zig\",\"first\":1," ++
                "\"last\":100,\"total\":300,\"more\":true}]}",
        };
        _ = try guide.turn(arena, context, &.{script_of(&.{json_batch})}, false);
        const after_json_whole = try guide.turn(arena, context, &.{script_of(&.{small_1})}, false);
        try testing.expect(std.mem.find(u8, after_json_whole, want) == null);

        const more_slice: Call = .{
            .name = "read",
            .args = "{\"path\":\"src/more.zig\",\"lines\":[101,200]}",
            .text = "path: src/more.zig\nlines: 101-200 of 300\n",
        };
        const after_more = try guide.turn(arena, context, &.{script_of(&.{more_slice})}, false);
        try testing.expectEqualStrings(try arena.print("{s}{s}", .{ PREFIX, want }), after_more);
    }
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const empty_batch: Call = .{
            .name = "read",
            .args = "{\"path\":[\"src/small.zig\",\"src/other.zig\"]}",
            .text = "",
        };
        _ = try guide.turn(arena, context, &.{script_of(&.{empty_batch})}, false);
        const after_empty = try guide.turn(arena, context, &.{script_of(&.{small_1})}, false);
        try testing.expect(std.mem.find(u8, after_empty, want) == null);
    }
}

test "guide old_text_edit: fires once per session on single-file find edit inside read range" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const context: Context = .{ .io = testing.io };

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const want = TEXT.get(.old_text_edit);
    // Never-read file does not fire.
    const unread_edit: Call = .{
        .name = "edit",
        .args = "{\"path\":\"src/unread.zig\",\"find\":\"a\",\"with\":\"b\"}",
        .text = "1 replacements in 1 files\nsrc/unread.zig: 1 (line 5: b)",
    };
    const out0 = try guide.turn(arena, context, &.{script_of(&.{unread_edit})}, false);
    try testing.expect(std.mem.find(u8, out0, want) == null);

    // Read lines 10-30 of src/a.zig.
    const read_a: Call = .{
        .name = "read",
        .args = "{\"path\":\"src/a.zig\",\"lines\":[10,30]}",
        .text = "path: src/a.zig\nlines: 10-30 of 100\n",
    };
    _ = try guide.turn(arena, context, &.{script_of(&.{read_a})}, false);

    // Edit outside the read range (line 50) does not fire.
    const outside_edit: Call = .{
        .name = "edit",
        .args = "{\"path\":\"src/a.zig\",\"find\":\"x\",\"with\":\"y\"}",
        .text = "1 replacements in 1 files\nsrc/a.zig: 1 (line 50: y)",
    };
    const out1 = try guide.turn(arena, context, &.{script_of(&.{outside_edit})}, false);
    try testing.expect(std.mem.find(u8, out1, want) == null);

    // Positional edit inside range does not fire.
    const pos_edit: Call = .{
        .name = "edit",
        .args = "{\"path\":\"src/a.zig\",\"lines\":[15,16],\"replace\":\"z\"}",
        .text = "edited src/a.zig",
    };
    const out2 = try guide.turn(arena, context, &.{script_of(&.{pos_edit})}, false);
    try testing.expect(std.mem.find(u8, out2, want) == null);

    // Multi-file glob edit does not fire.
    const glob_edit: Call = .{
        .name = "edit",
        .args = "{\"glob\":\"src/*.zig\",\"path\":\"src/a.zig\",\"find\":\"x\",\"with\":\"y\"}",
        .text = "1 replacements in 1 files\nsrc/a.zig: 1 (line 20: y)",
    };
    const out3 = try guide.turn(arena, context, &.{script_of(&.{glob_edit})}, false);
    try testing.expect(std.mem.find(u8, out3, want) == null);

    // Single-file find edit inside read range (line 20) fires.
    const inside_edit: Call = .{
        .name = "edit",
        .args = "{\"path\":\"src/a.zig\",\"find\":\"x\",\"with\":\"y\"}",
        .text = "1 replacements in 1 files\nsrc/a.zig: 1 (line 20: y)",
    };
    const fired = try guide.turn(arena, context, &.{script_of(&.{inside_edit})}, false);
    const want_line = try arena.print("{s}{s}", .{ PREFIX, want });
    try testing.expect(std.mem.find(u8, fired, want_line) != null);

    // At most once per session.
    const second = try guide.turn(arena, context, &.{script_of(&.{inside_edit})}, false);
    try testing.expect(std.mem.find(u8, second, want) == null);
}

test "guide TR-7: read-only or outside-cwd bash after another writer gives no changed line" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "a" });

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = io, .cwd = cwd };
    try guide.begin(io, cwd);

    // Another writer changes a file; a read-only direct bash gets no changed line.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "other writer\n" });
    const ro_direct = [_]Call{.{ .name = "bash", .args = "{\"command\":\"ls -la\"}" }};
    const line1 = try guide.turn(arena, context, &ro_direct, false);
    try testing.expect(std.mem.find(u8, line1, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    // Another writer changes a file; a codemode script with only read-only bash gets none.
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "other writer 2\n" });
    const ro_script = [_]Call{script_of(&.{
        .{ .name = "bash", .args = "{\"command\":\"df -h\"}" },
    })};
    const line2 = try guide.turn(arena, context, &ro_script, false);
    try testing.expect(std.mem.find(u8, line2, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    // A command targeting another directory outside cwd does not credit cwd changes to it.
    try tmp.dir.writeFile(io, .{ .sub_path = "d.txt", .data = "other writer 3\n" });
    const other_cd = [_]Call{.{
        .name = "bash",
        .args = "{\"command\":\"cd /elsewhere && git merge side\"}",
    }};
    const line3 = try guide.turn(arena, context, &other_cd, false);
    try testing.expect(std.mem.find(u8, line3, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    try tmp.dir.writeFile(io, .{ .sub_path = "e.txt", .data = "other writer 4\n" });
    const other_git_c = [_]Call{.{
        .name = "bash",
        .args = "{\"command\":\"git -C /elsewhere merge side\"}",
    }};
    const line4 = try guide.turn(arena, context, &other_git_c, false);
    try testing.expect(std.mem.find(u8, line4, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);
}

test "guide TR-7: edit to a git-ignored path or outside worktree gives no changed line" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = ".ymir/local/\n" });
    try tmp.dir.createDirPath(io, ".ymir/local/runs/r1");
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/runs/r1/ledger.md", .data = "note\n" });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const x = 1;\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", ".gitignore", "src/a.zig" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "a" });

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = io, .cwd = cwd };
    try guide.begin(io, cwd);

    const ignored_edit = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\".ymir/local/runs/r1/ledger.md\"}",
    }};
    const line1 = try guide.turn(arena, context, &ignored_edit, false);
    try testing.expect(std.mem.find(u8, line1, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    const outside_rel = [_]Call{.{ .name = "write", .args = "{\"path\":\"../outside.txt\"}" }};
    const line2 = try guide.turn(arena, context, &outside_rel, false);
    try testing.expect(std.mem.find(u8, line2, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    // True case: editing a tracked source file still produces the changed line.
    const real_edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }};
    const line3 = try guide.turn(arena, context, &real_edit, false);
    try testing.expect(
        std.mem.find(u8, line3, "Changed since the last verification: src/a.zig") != null,
    );
}

test "guide TR-7: HEAD move by git merge or checkout resets baseline with no changed line" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "base" });
    try test_git(io, cwd, &.{ "checkout", "-qb", "side" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "from side\n" });
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "side" });
    try test_git(io, cwd, &.{ "checkout", "-q", "main" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "on main\n" });
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "main2" });

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = io, .cwd = cwd };
    try guide.begin(io, cwd);

    // Non-ancestor checkout moves HEAD: resets baseline, no changed line.
    try test_git(io, cwd, &.{ "checkout", "-q", "side" });
    const co = [_]Call{.{ .name = "bash", .args = "{\"command\":\"git checkout side\"}" }};
    const line1 = try guide.turn(arena, context, &co, false);
    try testing.expect(std.mem.find(u8, line1, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    // Earlier edit followed by clean merge moves HEAD: resets baseline, no changed line.
    try test_git(io, cwd, &.{ "checkout", "-q", "main" });
    guide.print = try tree_print.of(testing.allocator, io, cwd, .{});
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"c.txt\"}" }};
    _ = try guide.turn(arena, context, &edit, false);
    try testing.expectEqual(phase_module.Phase.changed, guide.phase.phase);
    try guide.ensure_print(io, cwd);
    try test_git(io, cwd, &.{ "merge", "-q", "--no-edit", "side" });
    const merge = [_]Call{.{ .name = "bash", .args = "{\"command\":\"git merge side\"}" }};
    const line2 = try guide.turn(arena, context, &merge, false);
    try testing.expect(std.mem.find(u8, line2, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);
}

test "guide TR-7: argument check error or non-verify bash exit gives no verification failed line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = testing.io, .cwd = "/p" };

    // First make a real edit so we are in the changed phase.
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }};
    _ = try guide.turn(arena, context, &edit, false);
    try testing.expectEqual(phase_module.Phase.changed, guide.phase.phase);

    // Failed helper argument check (no nested call): no verification failed line.
    const arg_err = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"query{limit=400}\"}",
        .text = "query: limit must be 1..200",
        .failed = true,
    }};
    const line1 = try guide.turn(arena, context, &arg_err, false);
    try testing.expect(std.mem.find(u8, line1, "The verification failed") == null);
    try testing.expectEqual(phase_module.Phase.changed, guide.phase.phase);

    // Non-verify bash nonzero exit (git merge-base --is-ancestor): no verification failed line.
    const git_check = [_]Call{.{
        .name = "bash",
        .args = "{\"command\":\"git merge-base --is-ancestor main HEAD\"}",
        .text = "exit 1",
        .failed = true,
    }};
    const line2 = try guide.turn(arena, context, &git_check, false);
    try testing.expect(std.mem.find(u8, line2, "The verification failed") == null);
    try testing.expectEqual(phase_module.Phase.changed, guide.phase.phase);

    // True case: failed zig build still produces "The verification failed".
    const build_fail = [_]Call{.{
        .name = "bash",
        .args = "{\"command\":\"zig build check\"}",
        .text = "exit 1",
        .failed = true,
    }};
    const line3 = try guide.turn(arena, context, &build_fail, false);
    try testing.expect(std.mem.find(u8, line3, "The verification failed") != null);
    try testing.expectEqual(phase_module.Phase.failed, guide.phase.phase);
}
test "guide: route_loose fires for 2+ start verbs or 2nd start while a child runs" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const ctx: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    };
    const two_starts = [_]Call{
        .{ .name = "subagent.code", .args = "{\"task\":\"implement A\"}" },
        .{ .name = "subagent.fix", .args = "{\"task\":\"fix B\"}" },
    };
    const first = try guide.hint(arena, ctx, &two_starts, false);
    try testing.expectEqualStrings(
        "These lanes belong together: use workflow.start{name=\"lane\", args={...}} or " ++
            "workflow.start{code=[=[local a=subagent.code{task=args.a, accept=args.accept_a}; " ++
            "local r=subagent.review{of=a.run}]=], args={...}} " ++
            "(or agent.orchestrator{goal=...} for an open-ended goal).",
        first,
    );

    const live = [_][]const u8{"w1"};
    const ctx_live: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    };
    const one_more = [_]Call{
        .{ .name = "subagent.fix", .args = "{\"task\":\"fix C\"}" },
    };
    const second = try guide.hint(arena, ctx_live, &one_more, false);
    try testing.expect(std.mem.find(u8, second, "subagent.fix{task=args.a") != null);

    // Cap: GUIDE_HINT_MAX (2) per session.
    const third = try guide.hint(arena, ctx_live, &one_more, false);
    try testing.expectEqualStrings("", third);
}

test "guide: route_loose stays silent when one start verb, workflow, review of ended, or subagent" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const one = [_]Call{.{ .name = "subagent.code", .args = "{\"task\":\"one\"}" }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &one, false));

    const two = [_]Call{
        .{ .name = "subagent.code", .args = "{\"task\":\"a\"}" },
        .{ .name = "subagent.code", .args = "{\"task\":\"b\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .in_workflow = true },
    }, &two, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .subagent },
    }, &two, false));

    const live = [_][]const u8{"w1"};
    const review_ended = [_]Call{
        .{ .name = "subagent.review", .args = "{\"of\":\"w0\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    }, &review_ended, false));

    const eval_ended = [_]Call{
        .{ .name = "subagent.eval", .args = "{\"of\":\"w0\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    }, &eval_ended, false));
}

test "guide: route_inline fires once on multi-file prod edit or active coordination" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const want = PREFIX ++ "You are doing a code stage by hand: subagent.code{inline=true, " ++
        "task=...} returns its checklist and the fields deliver{} needs; then " ++
        "deliver{verb=\"code\", ...}.";

    // Plain 1-2 prod-file edits stay silent (do small tasks directly).
    var small: Guide = .init(testing.allocator);
    defer small.deinit();
    const two_edits = [_]Call{
        .{
            .name = "edit",
            .args = "{\"path\":\"/w/src/a.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"/w/src/b.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
        },
    };
    const ctx: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .inline_verb = .code },
    };
    const out_two = try small.turn(arena, ctx, &two_edits, false);
    try testing.expect(std.mem.find(u8, out_two, "code stage by hand") == null);

    // A 3rd distinct prod file crosses the multi-file threshold and fires once.
    const third_edit = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"/w/src/c.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
    }};
    try testing.expectEqualStrings(want, try small.turn(arena, ctx, &third_edit, false));

    // Limit is 1 per session: a 4th prod edit does not nag again.
    const fourth_edit = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"/w/src/d.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
    }};
    const out_fourth = try small.turn(arena, ctx, &fourth_edit, false);
    try testing.expect(std.mem.find(u8, out_fourth, "code stage by hand") == null);

    // Active coordination (e.g., live non-edit child) triggers on the first prod edit.
    var coord: Guide = .init(testing.allocator);
    defer coord.deinit();
    const live = [_][]const u8{"yw_inv"};
    const one_edit = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"/w/src/app.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
    }};
    const coord_ctx: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .inline_verb = .code, .live_children = &live },
    };
    try testing.expectEqualStrings(want, try coord.turn(arena, coord_ctx, &one_edit, false));
}

test "guide: route_inline stays silent on verified, failed, test/doc, open stage, or C17" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const three_prod = [_]Call{
        .{
            .name = "edit",
            .args = "{\"path\":\"/w/src/a.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"/w/src/b.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"/w/src/c.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
        },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .inline_stage_open = true },
    }, &three_prod, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .c17_enabled = true },
    }, &three_prod, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .has_live_child_for_edit = true },
    }, &three_prod, false));

    // Doc-only and test-only edits never fire route_inline even across 3+ files.
    const docs_and_tests = [_]Call{
        .{
            .name = "edit",
            .args = "{\"path\":\"/w/src/a_test.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"/w/src/b_test.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
        },
        .{ .name = "write", .args = "{\"path\":\"/w/docs/notes.md\",\"content\":\"hi\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &docs_and_tests, false));

    const run_write = [_]Call{.{
        .name = "write",
        .args = "{\"path\":\"/w/.ymir/local/runs/r1/out/notes.md\",\"content\":\"hi\"}",
    }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &run_write, false));

    const outside_write = [_]Call{.{
        .name = "write",
        .args = "{\"path\":\"/scratch/notes.md\",\"content\":\"hi\"}",
    }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &outside_write, false));

    // A batch that already passes verification keeps its Done line instead of route_inline.
    var verified: Guide = .init(testing.allocator);
    defer verified.deinit();
    const edit_and_pass = [_]Call{
        three_prod[0],
        three_prod[1],
        three_prod[2],
        .{
            .name = "bash",
            .args = "{\"command\":\"zig build test\"}",
            .text = "ok",
        },
    };
    const out_done = try verified.turn(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .answer = &.{"Done when: `zig build test`."},
        .route = .{ .role = .main },
    }, &edit_and_pass, false);
    try testing.expect(std.mem.find(u8, out_done, "code stage by hand") == null);
    try testing.expect(std.mem.find(u8, out_done, "Done:") != null);

    // A batch whose verification fails keeps the failure line instead of route_inline.
    var failing: Guide = .init(testing.allocator);
    defer failing.deinit();
    const edit_and_fail = [_]Call{
        three_prod[0],
        three_prod[1],
        three_prod[2],
        .{
            .name = "bash",
            .args = "{\"command\":\"zig build check\"}",
            .text = "src/a.zig:10: error: boom",
            .failed = true,
        },
    };
    const out_fail = try failing.turn(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &edit_and_fail, false);
    try testing.expect(std.mem.find(u8, out_fail, "code stage by hand") == null);
    try testing.expect(std.mem.find(u8, out_fail, "The verification failed") != null);
}

test "guide: route_result fires for refused result or empty pass_schema" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const done_call = [_]Call{.{ .name = "done", .failed = true, .refused = true }};
    const out_done = try guide.turn(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .subagent,
            .result_issue = .{
                .verb = .code,
                .call = .done,
                .missing_fields = "files, tests",
                .result_form = "files={...}, tests={...}",
            },
        },
    }, &done_call, false);
    try testing.expectEqualStrings(
        PREFIX ++ "The code result needs: files, tests. Form: " ++
            "done{status=\"pass\", summary=..., checks={{cmd=..., exit=0}}, " ++
            "result={files={...}, tests={...}}}.",
        out_done,
    );

    const deliver_call = [_]Call{.{ .name = "deliver", .failed = true }};
    const out_deliver = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .result_issue = .{
                .verb = .review,
                .call = .deliver,
                .missing_fields = "verdict, findings",
                .result_form = "verdict=\"approve\", findings={}",
            },
        },
    }, &deliver_call, false);
    try testing.expectEqualStrings(
        "The review result needs: verdict, findings. Form: " ++
            "deliver{status=\"pass\", summary=..., checks={{cmd=..., exit=0}}, " ++
            "result={verdict=\"approve\", findings={}}}.",
        out_deliver,
    );
}

test "guide: route_result stays silent when validated or issues/blocked with summary" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const done_call = [_]Call{.{ .name = "done" }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .subagent,
            .result_issue = .{
                .verb = .code,
                .missing_fields = "files",
                .result_form = "files={...}",
                .validated = true,
            },
        },
    }, &done_call, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .subagent,
            .result_issue = .{
                .verb = .code,
                .missing_fields = "files",
                .result_form = "files={...}",
                .status = .issues,
                .has_summary = true,
            },
        },
    }, &done_call, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .result_issue = .{
                .verb = .code,
                .missing_fields = "files",
                .result_form = "files={...}",
                .status = .blocked,
                .has_summary = true,
            },
        },
    }, &done_call, false));
}

test "guide: route_children fires for done or turn end with live children" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const live = [_][]const u8{ "w12", "w13" };
    const done_call = [_]Call{.{ .name = "done", .args = "{\"status\":\"pass\"}" }};
    const out = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    }, &done_call, false);
    try testing.expectEqualStrings(
        "Your subagents w12, w13 still run; their ends come as mail. Next: " ++
            "subagent.wait{ids={\"w12\", \"w13\"}}; or subagent.cancel{id=...} for one you " ++
            "no longer need.",
        out,
    );

    const out_end = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .orchestrator, .live_children = &live, .turn_ending = true },
    }, &.{}, false);
    try testing.expect(std.mem.find(u8, out_end, "subagent.wait{ids={\"w12\", \"w13\"}}") != null);
}

test "guide: route_children stays silent when no live children or batch already waits" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const done_call = [_]Call{.{ .name = "done", .args = "{\"status\":\"pass\"}" }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &done_call, false));

    const live = [_][]const u8{"w12"};
    const waits = [_]Call{
        .{ .name = "subagent.wait", .args = "{\"ids\":[\"w12\"]}" },
        .{ .name = "done", .args = "{\"status\":\"pass\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    }, &waits, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .live_children = &live,
            .turn_ending = true,
            .batch_waits = true,
        },
    }, &.{}, false));
}

test "guide: route_refused fires for RouteRefusal and InputRefusal" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const refused_call = [_]Call{.{ .name = "subagent.code", .refused = true, .failed = true }};
    const out1 = try guide.turn(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .subagent,
            .refusal = .{
                .kind = .route,
                .reason = "subagent cannot start subagents",
                .allowed_call = "done{status=\"blocked\", summary=\"...\"}",
            },
        },
    }, &refused_call, false);
    try testing.expectEqualStrings(
        PREFIX ++ "Refused (subagent cannot start subagents). The allowed call: " ++
            "done{status=\"blocked\", summary=\"...\"}",
        out1,
    );

    const out2 = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .refusal = .{
                .kind = .input,
                .reason = "missing accept",
                .allowed_call = "subagent.code{task=\"...\", accept={\"...\"}}",
            },
        },
    }, &refused_call, false);
    try testing.expectEqualStrings(
        "Refused (missing accept). The allowed call: " ++
            "subagent.code{task=\"...\", accept={\"...\"}}",
        out2,
    );
}

test "guide: route_refused stays silent when no refusal or same refusal already guided" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &.{}, false));

    const ctx: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .refusal = .{
                .kind = .input,
                .reason = "missing accept",
                .allowed_call = "subagent.code{task=\"...\", accept={\"...\"}}",
            },
        },
    };
    const first = try guide.hint(arena, ctx, &.{}, false);
    try testing.expect(first.len > 0);
    // Same refusal in the same session stays silent.
    const repeat = try guide.hint(arena, ctx, &.{}, false);
    try testing.expectEqualStrings("", repeat);
}

test "guide: route_status fires for 2+ status calls or status within 30 s with no mail" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const expected =
        "Each end arrives as mail with its typed result; a status call before that returns " ++
        "nothing new. subagent.list{} gives one row per subagent in one call; " ++
        "wait{mail=true} waits for the next end.";

    const two_status = [_]Call{
        .{ .name = "subagent.status", .args = "{\"id\":\"w1\"}" },
        .{ .name = "subagent.status", .args = "{\"id\":\"w2\"}" },
    };
    const out1 = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &two_status, false);
    try testing.expectEqualStrings(expected, out1);

    const one_status = [_]Call{
        .{ .name = "subagent.status", .args = "{\"id\":\"w1\"}" },
    };
    const out2 = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .orchestrator,
            .seconds_since_start = 12,
            .mail_since_start = false,
        },
    }, &one_status, false);
    try testing.expectEqualStrings(expected, out2);
}

test "guide: route_status stays silent when one status call after 30 s or mail arrived" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const one_status = [_]Call{
        .{ .name = "subagent.status", .args = "{\"id\":\"w1\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .seconds_since_start = 45, .mail_since_start = false },
    }, &one_status, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .seconds_since_start = 10, .mail_since_start = true },
    }, &one_status, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .subagent, .seconds_since_start = 5, .mail_since_start = false },
    }, &one_status, false));
}

test "guide: route_clone fires for start verb with query_skip covered by session scout" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const scout = [_]Call{.{
        .name = "query",
        .text = "Evidence s7-ab (scope: server/src/agent)\n",
    }};
    _ = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &scout, false);

    const start_skip = [_]Call{.{
        .name = "subagent.code",
        .args = "{\"task\":\"update server/src/agent/guide.zig\",\"query_skip\":\"known\"}",
    }};
    const out = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &start_skip, false);
    try testing.expect(std.mem.find(u8, out, "s7-ab (server/src/agent)") != null);
    try testing.expect(
        std.mem.find(u8, out, "subagent.code{..., query={{clone=\"s7-ab\"}}}") != null,
    );
}

test "guide: route_clone stays silent when query passed or no session scout" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const start_skip = [_]Call{.{
        .name = "subagent.code",
        .args = "{\"task\":\"update server/src/agent/guide.zig\",\"query_skip\":\"known\"}",
    }};
    // No session scout yet.
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &start_skip, false));

    const scout = [_]Call{.{
        .name = "query",
        .text = "Evidence s7-ab (scope: server/src/agent)\n",
    }};
    _ = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &scout, false);

    const with_scout = [_]Call{.{
        .name = "subagent.code",
        .args = "{\"task\":\"update server/src/agent/guide.zig\"," ++
            "\"query\":[{\"clone\":\"s7-ab\"}]}",
    }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &with_scout, false));
}

test "guide: route_review fires for code/fix/integrate pass without review" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const out = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w12", .verb = .code },
        },
    }, &.{}, false);
    try testing.expectEqualStrings(
        "w12 (code) passed its checks. A merge needs a review: subagent.review{of=\"w12\"}; " ++
            "or put both in one workflow next time.",
        out,
    );
}

test "guide: route_review stays silent when reviewed, non-code verb, or delivered inline" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w12", .verb = .code, .has_review = true },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w13", .verb = .investigate },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w14", .verb = .design },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w15", .verb = .docs },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w16", .verb = .fix, .delivered_inline = true },
        },
    }, &.{}, false));

    // Current batch starts review of w12 -> silent.
    const review_now = [_]Call{
        .{ .name = "subagent.review", .args = "{\"of\":\"w12\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w12", .verb = .code },
        },
    }, &review_now, false));
}

test "guide: route_cleanup fires for cleanup refused with not_merged_not_saved" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const cleanup_call = [_]Call{.{
        .name = "subagent.cleanup",
        .args = "{\"ids\":[\"w12\"]}",
        .refused = true,
        .failed = true,
    }};
    const out = try guide.turn(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .cleanup_refusal = .{ .id = "w12", .kind = .not_merged_not_saved },
        },
    }, &cleanup_call, false);
    try testing.expectEqualStrings(
        PREFIX ++ "w12 holds commits that are not in main. Save first: " ++
            "subagent.handoff{id=\"w12\"} (writes a bundle), then " ++
            "subagent.cleanup{ids={\"w12\"}}.",
        out,
    );
}

test "guide: route_cleanup stays silent when branch is merged or saved" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .cleanup_refusal = .{ .id = "w12", .kind = .none },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .cleanup_refusal = .{ .id = "w12", .kind = .other },
        },
    }, &.{}, false));
}

test "guide: route bench replay produces no route guide line" {
    // Recorded bench batch: main opens an inline stage, edits a checkout file, runs checks,
    // starts one single subagent with a cloned scout, and waits for its child before done.
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const scout_batch = [_]Call{.{
        .name = "query",
        .text = "Evidence s1-00 (scope: server/src/agent)\n",
    }};
    _ = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &scout_batch, false);

    const inline_edit = [_]Call{
        .{
            .name = "edit",
            .args = "{\"path\":\"/w/server/src/agent/guide.zig\"," ++
                "\"lines\":[1,1],\"replace\":\"b\"}",
        },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .inline_stage_open = true },
    }, &inline_edit, false));

    const one_start = [_]Call{.{
        .name = "subagent.code",
        .args = "{\"task\":\"update server/src/agent\",\"query\":[{\"clone\":\"s1-00\"}]}",
    }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &one_start, false));

    const live = [_][]const u8{"w1"};
    const wait_and_done = [_]Call{
        .{ .name = "subagent.wait", .args = "{\"ids\":[\"w1\"]}" },
        .{ .name = "done", .args = "{\"status\":\"pass\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .live_children = &live,
            .ended_pass = .{ .id = "w1", .verb = .code, .has_review = true },
        },
    }, &wait_and_done, false));
}

test "guide: route classifies bare globals and detects nested edits" {
    const route_mod = @import("guide_route.zig");
    const Case = struct { bare: []const u8, expected: route_mod.ParsedCall };
    const cases = [_]Case{
        .{ .bare = "read", .expected = .read_call },
        .{ .bare = "write", .expected = .edit_call },
        .{ .bare = "edit", .expected = .edit_call },
        .{ .bare = "bash", .expected = .exec_call },
        .{ .bare = "run", .expected = .exec_call },
        .{ .bare = "grep", .expected = .read_call },
        .{ .bare = "skill", .expected = .other },
        .{ .bare = "ask_user", .expected = .other },
    };
    for (cases) |case| {
        try testing.expectEqual(case.expected, route_mod.classify_call(case.bare, null));
    }

    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const live = [_][]const u8{"yw_inv"};
    const ctx: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .inline_verb = .code, .live_children = &live },
    };

    // Bare edit and nested codemode bare write fire route_inline identically.
    const bare_edit = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"/w/src/app.zig\",\"lines\":[1,1],\"replace\":\"b\"}",
    }};
    var g1: Guide = .init(testing.allocator);
    defer g1.deinit();
    const out_prefixed = try g1.hint(arena, ctx, &bare_edit, false);

    const bare_nested = [_]Call{.{ .name = "write", .args = "{\"path\":\"/w/src/app.zig\"}" }};
    const codemode_call = [_]Call{.{ .name = "codemode", .nested = &bare_nested }};
    var g2: Guide = .init(testing.allocator);
    defer g2.deinit();
    const out_nested = try g2.hint(arena, ctx, &codemode_call, false);
    try testing.expect(out_prefixed.len > 0);
    try testing.expectEqualStrings(out_prefixed, out_nested);

    // Bare read, grep, scout, and run never trigger route_inline.
    const read_only = [_]Call{
        .{ .name = "read", .args = "{\"path\":\"/w/src/app.zig\"}" },
        .{ .name = "grep", .args = "{\"pattern\":\"fn\",\"path\":\"/w/src\"}" },
        .{ .name = "query", .args = "{\"path\":\"/w/src\"}" },
        .{ .name = "run", .args = "{\"cmd\":\"git status\"}" },
    };
    var g3: Guide = .init(testing.allocator);
    defer g3.deinit();
    try testing.expectEqualStrings("", try g3.hint(arena, ctx, &read_only, false));
}

test "guide: pure read codemode, edit-only, and precomputed tree_diff batches skip git scans" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const base_print: tree_print.Print = .{ .hash = 42, .git = true };
    guide.print = base_print;
    // Non-existent cwd proves no git subprocess is spawned on any of these turns.
    const ctx: Context = .{ .io = testing.io, .cwd = "/nonexistent-guide-skip-git-path" };

    // Pure codemode with no nested calls and explicit unrecorded_effect=false skips tree scan.
    const empty_script = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"return 'ok'\"}",
        .unrecorded_effect = false,
    }};
    _ = try guide.turn(arena, ctx, &empty_script, false);
    try testing.expectEqual(base_print, guide.print.?);
    try testing.expect(!guide.print_stale);

    // Edit-only batch marks print_stale without spawning git.
    const edit_only = [_]Call{.{
        .name = "codemode",
        .nested = &.{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }},
        .unrecorded_effect = false,
    }};
    _ = try guide.turn(arena, ctx, &edit_only, false);
    try testing.expect(guide.print_stale);

    // Shell batch carrying precomputed tree_diff and tree_after reuses them without spawning git.
    const next_print: tree_print.Print = .{ .hash = 99, .git = true };
    const shell_precomputed = [_]Call{.{
        .name = "codemode",
        .nested = &.{.{ .name = "bash", .args = "{\"command\":\"make\"}" }},
        .unrecorded_effect = false,
        .tree_before = base_print,
        .tree_diff = .unchanged,
        .tree_after = next_print,
    }};
    _ = try guide.turn(arena, ctx, &shell_precomputed, false);
    try testing.expectEqual(next_print, guide.print.?);
    try testing.expect(!guide.print_stale);

    // Matching tree_before when print_stale is false also reuses precomputed diff without git.
    const third_print: tree_print.Print = .{ .hash = 101, .git = true };
    const shell_matching = [_]Call{.{
        .name = "codemode",
        .nested = &.{.{ .name = "bash", .args = "{\"command\":\"make\"}" }},
        .unrecorded_effect = false,
        .tree_before = next_print,
        .tree_diff = .unchanged,
        .tree_after = third_print,
    }};
    _ = try guide.turn(arena, ctx, &shell_matching, false);
    try testing.expectEqual(third_print, guide.print.?);
    try testing.expect(!guide.print_stale);

    // TestReuse-skipped shell batch (.tree_diff = .unchanged, .tree_after = null) keeps print.
    const reuse_hit = [_]Call{.{
        .name = "codemode",
        .nested = &.{.{ .name = "bash", .args = "{\"command\":\"./test.sh a > log 2>&1\"}" }},
        .unrecorded_effect = false,
        .tree_before = third_print,
        .tree_diff = .unchanged,
        .tree_after = null,
    }};
    _ = try guide.turn(arena, ctx, &reuse_hit, false);
    try testing.expectEqual(third_print, guide.print.?);
    try testing.expect(!guide.print_stale);

    // Shell + edit batch with tree_after = null (post-shell edit) marks print_stale = true.
    const shell_and_edit = [_]Call{.{
        .name = "codemode",
        .nested = &.{
            .{ .name = "bash", .args = "{\"command\":\"make\"}" },
            .{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" },
        },
        .unrecorded_effect = false,
        .tree_before = third_print,
        .tree_diff = .unchanged,
        .tree_after = null,
    }};
    _ = try guide.turn(arena, ctx, &shell_and_edit, false);
    try testing.expect(guide.print_stale);
}

test "guide: detects between-turn writes and multi-call codemode shell changes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var env_map = try testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    var git_env = try tree_print.git_environment(testing.allocator, &env_map);
    defer git_env.deinit();
    try git_env.put("GIT_CEILING_DIRECTORIES", std.fs.path.dirname(cwd).?);
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    guide.git_env = &git_env;
    try guide.begin(testing.io, cwd);
    const p0 = guide.print.?;

    // External process / background job mutates the tree between turns.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ext.txt", .data = "external\n" });
    const tree: tree_print.Tree = .{ .io = testing.io, .cwd = cwd, .git_env = &git_env };
    const p1 = try tree.take(testing.allocator, .{});
    try testing.expect(p1.hash != p0.hash);

    // Single codemode call reports .unchanged from its own p1->p1 scan, but guide compares
    // tree_before (p1) against guide.print (p0), falls back to diff_print, and detects the change.
    const ctx: Context = .{ .io = testing.io, .cwd = cwd };
    const between_turn = [_]Call{.{
        .name = "codemode",
        .nested = &.{.{ .name = "bash", .args = "{\"command\":\"make\"}" }},
        .unrecorded_effect = false,
        .tree_before = p1,
        .tree_diff = .unchanged,
        .tree_after = p1,
    }};
    _ = try guide.turn(arena, ctx, &between_turn, false);
    try testing.expect(guide.mutated);
    try testing.expectEqual(p1.hash, guide.print.?.hash);
    try testing.expect(!guide.print_stale);

    // Multi-call batch with codemode ignores single-call precomputed diff and scans against print.
    var g2: Guide = .init(testing.allocator);
    defer g2.deinit();
    g2.git_env = &git_env;
    try g2.ensure_print(testing.io, cwd);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "multi.txt", .data = "from multi\n" });
    const multi_batch = [_]Call{
        .{
            .name = "codemode",
            .nested = &.{.{ .name = "bash", .args = "{\"command\":\"make\"}" }},
            .unrecorded_effect = false,
            .tree_before = p1,
            .tree_diff = .unchanged,
            .tree_after = p1,
        },
        .{ .name = "read", .args = "{\"path\":\"a.txt\"}" },
    };
    _ = try g2.turn(arena, ctx, &multi_batch, false);
    try testing.expect(g2.mutated);
}

test "guide: rejects null tree_before precomputed and handles stale or null print baselines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "one\n" });
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var env_map = try testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    var git_env = try tree_print.git_environment(testing.allocator, &env_map);
    defer git_env.deinit();
    try git_env.put("GIT_CEILING_DIRECTORIES", std.fs.path.dirname(cwd).?);
    const tree: tree_print.Tree = .{ .io = testing.io, .cwd = cwd, .git_env = &git_env };
    const ctx: Context = .{ .io = testing.io, .cwd = cwd };

    // C1: guide.print is fresh (p0), external write happens, call arrives with tree_before=null,
    // tree_diff=.unchanged, tree_after=null -> must reject precomputed and detect the change.
    var g1: Guide = .init(testing.allocator);
    defer g1.deinit();
    g1.git_env = &git_env;
    try g1.begin(testing.io, cwd);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "ext.txt", .data = "between\n" });
    const p1 = try tree.take(testing.allocator, .{});
    const null_before = [_]Call{.{
        .name = "codemode",
        .nested = &.{.{ .name = "bash", .args = "{\"command\":\"make\"}" }},
        .unrecorded_effect = false,
        .tree_before = null,
        .tree_diff = .unchanged,
        .tree_after = null,
    }};
    _ = try g1.turn(arena, ctx, &null_before, false);
    try testing.expect(g1.mutated);
    try testing.expectEqual(p1.hash, g1.print.?.hash);
    try testing.expect(!g1.print_stale);

    // C2a: guide.print is stale after a prior edit-only turn; next single call has tree_before=p2
    // and tree_diff=null -> must diff against calls[0].tree_before (not stale guide.print) so a
    // clean verification command is not misattributed as a mutation.
    var g2: Guide = .init(testing.allocator);
    defer g2.deinit();
    g2.git_env = &git_env;
    try g2.begin(testing.io, cwd);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "two\n" });
    const edit_batch = [_]Call{.{ .name = "edit", .args = "{\"path\":\"a.txt\"}" }};
    _ = try g2.turn(arena, ctx, &edit_batch, false);
    try testing.expect(g2.print_stale);
    try testing.expectEqual(phase_module.Phase.changed, g2.phase.phase);

    const p2 = try tree.take(testing.allocator, .{});
    const verify_with_before = [_]Call{.{
        .name = "codemode",
        .nested = &.{.{ .name = "bash", .args = "{\"command\":\"make\"}" }},
        .unrecorded_effect = false,
        .tree_before = p2,
        .tree_diff = null,
        .tree_after = null,
    }};
    _ = try g2.turn(arena, ctx, &verify_with_before, false);
    try testing.expectEqual(phase_module.Phase.checked, g2.phase.phase);
    try testing.expectEqual(p2.hash, g2.print.?.hash);
    try testing.expect(!g2.print_stale);

    // C2b: guide.print is stale and call has tree_before=null, tree_diff=null -> must refresh
    // guide.print with take() and clear print_stale without diffing against stale print.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "a.txt", .data = "three\n" });
    _ = try g2.turn(arena, ctx, &edit_batch, false);
    try testing.expect(g2.print_stale);
    try testing.expectEqual(phase_module.Phase.changed, g2.phase.phase);
    const p3 = try tree.take(testing.allocator, .{});
    const verify_no_before = [_]Call{.{
        .name = "codemode",
        .nested = &.{.{ .name = "bash", .args = "{\"command\":\"make\"}" }},
        .unrecorded_effect = false,
        .tree_before = null,
        .tree_diff = null,
        .tree_after = null,
    }};
    _ = try g2.turn(arena, ctx, &verify_no_before, false);
    try testing.expectEqual(phase_module.Phase.checked, g2.phase.phase);
    try testing.expectEqual(p3.hash, g2.print.?.hash);
    try testing.expect(!g2.print_stale);

    // C2c: guide.print is null, single call has tree_before=p3 and tree_diff=null while the
    // shell wrote a file -> must diff against calls[0].tree_before and detect the mutation.
    var g3: Guide = .init(testing.allocator);
    defer g3.deinit();
    g3.git_env = &git_env;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "from_shell.txt", .data = "mut\n" });
    const p4 = try tree.take(testing.allocator, .{});
    const null_print_call = [_]Call{.{
        .name = "codemode",
        .nested = &.{.{ .name = "bash", .args = "{\"command\":\"make\"}" }},
        .unrecorded_effect = false,
        .tree_before = p3,
        .tree_diff = null,
        .tree_after = null,
    }};
    _ = try g3.turn(arena, ctx, &null_print_call, false);
    try testing.expect(g3.mutated);
    try testing.expectEqual(p4.hash, g3.print.?.hash);
    try testing.expect(!g3.print_stale);
}

test "first-try: shell tree change emits once, not on read-only scripts or with stale done_call" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    test_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "init" });

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    try guide.begin(io, cwd);

    // Earlier unrelated turn sets a Done when command.
    const read_call = [_]Call{.{ .name = "read", .args = "{\"path\":\"a.txt\"}" }};
    const read_script = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"read{}\"}",
        .nested = &read_call,
    }};
    _ = try guide.turn(arena, .{
        .io = io,
        .cwd = cwd,
        .answer = &.{"Done when: `zig build test_tools -Dfilter=\"verify table\"`"},
    }, &read_script, false);

    // New user request starts: stale done_call must not carry over.
    guide.request();
    const ctx: Context = .{ .io = io, .cwd = cwd };

    // A run{} tree change such as `git merge --abort` changes the tree without moving HEAD.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "changed\n" });
    const shell_abort = [_]Call{.{ .name = "bash", .args = "{\"command\":\"git merge --abort\"}" }};
    const changed_msg = "Changed since the last verification: files a command changed";
    const first = try guide.turn(arena, ctx, &shell_abort, false);
    try testing.expect(std.mem.find(u8, first, changed_msg) != null);
    try testing.expect(std.mem.find(u8, first, "verify table") == null);

    // Later read-only scripts must NOT repeat the stale [ymir guide] note.
    const ro1 = try guide.turn(arena, ctx, &read_script, false);
    try testing.expectEqualStrings("", ro1);
    const grep_call = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"one\",\"path\":\"a.txt\"}",
    }};
    const ro_grep = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"grep{}\"}",
        .nested = &grep_call,
    }};
    const ro2 = try guide.turn(arena, ctx, &ro_grep, false);
    try testing.expectEqualStrings("", ro2);

    // Even after another user request, a pure read-only script must NOT repeat it.
    guide.request();
    const ro3 = try guide.turn(arena, ctx, &read_script, false);
    try testing.expectEqualStrings("", ro3);

    // A second real tree change emits once, and subsequent read-only script stays quiet.
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "changed-again\n" });
    const shell_two = [_]Call{.{ .name = "bash", .args = "{\"command\":\"touch c.txt\"}" }};
    const second = try guide.turn(arena, ctx, &shell_two, false);
    try testing.expect(std.mem.find(u8, second, changed_msg) != null);
    const ro4 = try guide.turn(arena, ctx, &read_script, false);
    try testing.expectEqualStrings("", ro4);
}

test "guide: progressive read-only streak fires at 8 for edit roles and never for read-only roles" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const ctx_edit: Guide.Context = .{ .io = testing.io, .can_edit = true };
    const read_call = [_]Call{.{ .name = "grep", .args = "{\"pattern\":\"x\"}" }};

    for (0..7) |_| {
        const line = try guide.turn(arena, ctx_edit, &read_call, false);
        try testing.expect(std.mem.find(u8, line, "consecutive read-only calls") == null);
    }
    const eighth = try guide.turn(arena, ctx_edit, &read_call, false);
    try testing.expect(std.mem.find(u8, eighth, "[ymir guide] 8 consecutive read-only calls") != null);

    // New user request resets the streak.
    guide.request();
    try testing.expectEqual(@as(u32, 0), guide.read_only_streak);

    // Read-only roles (can_edit = false) NEVER receive the edit-nudge streak line.
    const ctx_ro: Guide.Context = .{ .io = testing.io, .can_edit = false };
    for (0..12) |_| {
        const line = try guide.turn(arena, ctx_ro, &read_call, false);
        try testing.expect(std.mem.find(u8, line, "consecutive read-only calls") == null);
    }
}
