//! The edit helpers against fake files: the changes, the counts and the writes.
const std = @import("std");
const testing = std.testing;
const helpers = @import("file_helpers.zig");
const unified_edit = @import("unified_edit.zig");
const AgentTool = @import("agent_tool.zig");
const context_budget = @import("context_budget.zig");
const unified_read = @import("unified_read.zig");
const model_text = @import("../harness/model_text.zig");
const output_cap = @import("../harness/cap.zig");

const Allocator = std.mem.Allocator;
/// Files in memory: reads give the text, list gives every path that ends with the glob's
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

    const VTABLE: helpers.Files.VTable = .{ .read = read, .list = list, .write = write };
    const UNIFIED_VTABLE: helpers.Files.VTable = .{
        .read = read,
        .list = list,
        .claim = claim,
        .write = write,
        .resolve_qid = resolve_qid,
        .auto_claim = auto_claim,
    };
    const CLAIM_FALLBACK_VTABLE: helpers.Files.VTable = .{
        .read = read,
        .list = list,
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
        if (std.mem.eql(u8, path, ".")) return .{ .folder = true };
        for (fake.paths, fake.texts) |p, t| {
            if (!std.mem.eql(u8, p, path)) continue;
            if (std.mem.findScalar(u8, t, 0) != null) return .{ .binary = true };
            return .{ .content = t };
        }
        return .{ .err = "no such file" };
    }

    fn list(
        context: *anyopaque,
        arena: Allocator,
        _: []const []const u8,
        globs: []const u8,
        _: u32,
    ) helpers.Failure!helpers.Found {
        const fake: *Fake = @ptrCast(@alignCast(context));
        const star = std.mem.findScalarLast(u8, globs, '*');
        const suffix = if (star) |at| globs[at + 1 ..] else globs;
        var paths: std.ArrayList([]const u8) = .empty;
        for (fake.paths) |p| {
            if (std.mem.endsWith(u8, p, suffix)) try paths.append(arena, p);
        }
        return .{ .paths = paths.items };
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

test "file helpers: a statement end counts brackets; has_line takes whole lines only" {
    try testing.expectEqual(@as(?usize, 10), helpers.statement_end("f(a,\n  b)\nx\n", 0));
    try testing.expectEqual(@as(?usize, null), helpers.statement_end("f(a,\n", 0));
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    try testing.expect(try helpers.has_line(state.allocator(), "a\nb\n", "b\n"));
    try testing.expect(!try helpers.has_line(state.allocator(), "a\nbb\n", "b\n"));
}

test "unified_edit: multi-file dry run validates without writing" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/a.zig"},
        .texts = &.{"const a = 1;\nconst b = 2;\n"},
    };
    const res_dry = try helpers.edit_structured(
        arena,
        fake.unified_files(),
        try args(arena, "{\"paths\":[\"src/a.zig\"],\"find\":\"1\",\"with\":\"2\",\"dry\":true}"),
    );
    try testing.expect(res_dry.ok);
    try testing.expect(!res_dry.written);
    try testing.expectEqual(@as(usize, 0), fake.written.items.len);
    try testing.expectStringStartsWith(res_dry.text, "dry run: ");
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
        try args(arena, "{\"paths\":[\"src/a.zig\"],\"find\":\"1\",\"with\":\"2\"}"),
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
        try args(arena, "{\"paths\":[\"src/a.zig\"],\"find\":\"1\",\"with\":\"2\"}"),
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

    // Unknown kinds enum, unknown mode enum, missing target, bad qid, expect, mix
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
            .json = "{\"mode\":\"bogus\",\"paths\":[\"src/a.zig\"]," ++
                "\"find\":\"old\",\"with\":\"n\"}",
            .needle = "unknown mode \"bogus\"",
        },
        .{
            .json = "{\"find\":\"old\",\"with\":\"new\",\"expect\":2}",
            .needle = "expected 2 replacements, found 3",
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
            .json = "{\"paths\":[\"src/a.zig\"],\"find\":\"a\",\"with\":\"b\"," ++
                "\"steps\":[{\"find\":\"a\",\"with\":\"b\"}]}",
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

test "unified_edit: disk recovery context bounds lines and bytes without showing staged bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. format_disk_context caps to 9 lines and 2048 bytes while staying valid UTF-8.
    var long_disk: std.ArrayList(u8) = .empty;
    for (1..21) |i| {
        try long_disk.print(arena, "line-{d:0>2}: ", .{i});
        // Multi-byte UTF-8 glyphs so truncation cannot split mid-codepoint.
        for (0..80) |_| try long_disk.appendSlice(arena, "é");
        try long_disk.append(arena, '\n');
    }
    const win = try unified_edit.format_disk_context(
        arena,
        "src/big.zig",
        long_disk.items,
        5,
        18,
    );
    try testing.expect(win.text.len > 0);
    try testing.expect(win.text.len <= unified_edit.RECOVERY_BYTES_MAX);
    try testing.expect(win.truncated);
    try testing.expect(win.last - win.first + 1 <= unified_edit.RECOVERY_LINES_MAX);
    try testing.expect(std.unicode.utf8ValidateSlice(win.text));
    var line5_buf: std.ArrayList(u8) = .empty;
    try line5_buf.appendSlice(arena, "line-05: ");
    for (0..80) |_| try line5_buf.appendSlice(arena, "é");
    const line5_tag = model_text.line_tag(line5_buf.items);
    const want_line5 = try std.fmt.allocPrint(arena, "  5#{s}\tline-05:", .{&line5_tag});
    try testing.expect(std.mem.find(u8, win.text, want_line5) != null);

    // 1b. Clipped single long line in format_disk_lines still emits tag of full disk line.
    const zs: [2400]u8 = @splat('z');
    const huge_line = "huge-" ++ zs ++ "-end";
    const huge_disk = try std.fmt.allocPrint(arena, "{s}\n", .{huge_line});
    const huge_win = try unified_edit.format_disk_context(arena, "src/huge.zig", huge_disk, 1, 1);
    try testing.expect(huge_win.truncated);
    try testing.expect(std.mem.find(u8, huge_win.text, "...") != null);
    const huge_tag = model_text.line_tag(huge_line);
    const want_huge = try std.fmt.allocPrint(arena, "  1#{s}\thuge-", .{&huge_tag});
    try testing.expect(std.mem.find(u8, huge_win.text, want_huge) != null);

    // 2. Out-of-range focus clamps to end of file and shows up to 9 trailing disk lines.
    const small_disk = "l1\nl2\nl3\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12\n";
    const tail_win = try unified_edit.format_disk_context(
        arena,
        "src/tail.zig",
        small_disk,
        99,
        105,
    );
    try testing.expectEqual(@as(u32, 4), tail_win.first);
    try testing.expectEqual(@as(u32, 12), tail_win.last);
    const l12_tag = model_text.line_tag("l12");
    const want_l12 = try std.fmt.allocPrint(arena, "  12#{s}\tl12\n", .{&l12_tag});
    try testing.expect(std.mem.find(u8, tail_win.text, want_l12) != null);
    // 3. Ambiguous bulk find (expect mismatch) includes disk lines, not replacement bytes.
    var amb_fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/a.zig"},
        .texts = &.{"const x = DISK_OLD;\nconst y = DISK_OLD;\nconst z = 3;\n"},
    };
    const amb_out = try helpers.edit(
        arena,
        amb_fake.unified_files(),
        try args(
            arena,
            "{\"paths\":[\"src/a.zig\"],\"find\":\"DISK_OLD\"," ++
                "\"with\":\"STAGED_NEW\",\"expect\":1}",
        ),
    );
    try testing.expect(amb_out.failed);
    try testing.expect(std.mem.find(u8, amb_out.text, "expected 1 replacements, found 2") != null);
    const disk_old_line = try std.fmt.allocPrint(
        arena,
        "  1#{s}\tconst x = DISK_OLD;\n",
        .{model_text.line_tag("const x = DISK_OLD;")},
    );
    try testing.expect(std.mem.find(u8, amb_out.text, disk_old_line) != null);
    try testing.expect(std.mem.find(u8, amb_out.text, "STAGED_NEW") == null);
    try testing.expectEqual(@as(usize, 0), amb_fake.written.items.len);

    // 4. Multi-step failure never displays staged bytes from earlier steps as disk bytes.
    var step_fake: Fake = .{
        .arena = arena,
        .paths = &.{"src/s.zig"},
        .texts = &.{"const a = ORIGINAL_DISK;\nconst b = ORIGINAL_DISK;\n"},
    };
    const step_out = try helpers.edit(
        arena,
        step_fake.unified_files(),
        try args(
            arena,
            "{\"paths\":[\"src/s.zig\"],\"expect\":1," ++
                "\"steps\":[{\"find\":\"ORIGINAL_DISK\",\"with\":\"STAGED_MUTATION\"}]}",
        ),
    );
    try testing.expect(step_out.failed);
    try testing.expect(std.mem.find(u8, step_out.text, "expected 1 changes, found 2") != null);
    const orig_disk_line = try std.fmt.allocPrint(
        arena,
        "  1#{s}\tconst a = ORIGINAL_DISK;\n",
        .{model_text.line_tag("const a = ORIGINAL_DISK;")},
    );
    try testing.expect(std.mem.find(u8, step_out.text, orig_disk_line) != null);
    try testing.expect(std.mem.find(u8, step_out.text, "STAGED_MUTATION") == null);
    try testing.expectEqual(@as(usize, 0), step_fake.written.items.len);
}
test "unified_edit: format_disk window and simulated syntax error helpers handle edge cases" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Medium range (<= 40 lines) emits complete disk window with fresh N#tag.
    var med_lines: [25][]const u8 = undefined;
    for (0..25) |idx| {
        med_lines[idx] = try std.fmt.allocPrint(arena, "const v_{d} = {d};", .{ idx + 1, idx + 1 });
    }
    const med_win = try unified_edit.format_edit_disk_window(arena, "med.zig", &med_lines, 3, 23);
    try testing.expect(!med_win.split_boundaries);
    try testing.expectEqual(@as(usize, 1), med_win.range_count);
    try testing.expectEqual(@as(u32, 1), med_win.ranges[0].first);
    try testing.expectEqual(@as(u32, 25), med_win.ranges[0].last);
    try testing.expect(std.mem.find(u8, med_win.text, "const v_1 = 1;") != null);
    try testing.expect(std.mem.find(u8, med_win.text, "const v_25 = 25;") != null);

    // 2. Large range (> 40 lines) emits head + tail boundaries with omitted count and N#tag.
    var big_lines: [70][]const u8 = undefined;
    for (0..70) |idx| {
        big_lines[idx] = try std.fmt.allocPrint(arena, "line_{d}\r", .{idx + 1});
    }
    const big_win = try unified_edit.format_edit_disk_window(arena, "big.zig", &big_lines, 5, 65);
    try testing.expect(big_win.split_boundaries);
    try testing.expectEqual(@as(usize, 2), big_win.range_count);
    try testing.expect(std.mem.find(u8, big_win.text, "lines omitted") != null);
    const t65 = model_text.line_tag("line_65");
    const exp_tail = try std.fmt.allocPrint(arena, "  65#{s}\tline_65\n", .{&t65});
    try testing.expect(std.mem.find(u8, big_win.text, exp_tail) != null);
    try testing.expect(std.mem.find(u8, big_win.text, "\r") == null);

    // 3. format_simulated_syntax_error handles CRLF, long UTF-8/non-UTF-8 bytes, and column > len.
    var long_buf: std.ArrayList(u8) = .empty;
    for (0..120) |_| try long_buf.appendSlice(arena, "é");
    try long_buf.appendSlice(arena, "\xff\xfe");
    const long_utf8 = long_buf.items;
    const sim_src = try std.fmt.allocPrint(
        arena,
        "fn a() void {{\r\n{s}\r\n    return;\r\n",
        .{long_utf8},
    );
    const sim_out = try unified_edit.format_simulated_syntax_error(arena, sim_src, .{
        .line = 2,
        .column = 999,
        .end_line = 2,
        .kind = .missing_token,
        .missing_token = "}",
        .before_errors = 0,
        .after_errors = 1,
    });
    try testing.expect(std.mem.find(u8, sim_out, "^ MISSING \"}\"") != null);
    try testing.expect(std.mem.find(u8, sim_out, "#") == null);
    try testing.expect(std.mem.find(u8, sim_out, "\r") == null);

    // 4. check_syntax_regression captures missing_token kind and token text.
    const before_zig = "fn ok() u32 {\n    return 1;\n}\n";
    const after_zig = "fn ok() u32 {\n    return 1;\n";
    switch (unified_edit.check_syntax_regression("t.zig", before_zig, after_zig, 1, 2)) {
        .ok => return error.TestUnexpectedResult,
        .introduced_error => |info| {
            try testing.expectEqual(@as(u32, 0), info.before_errors);
            try testing.expect(info.after_errors > 0);
            try testing.expect(info.line >= 1);
            try testing.expect(info.end_line >= info.line);
        },
    }
}
test "unified_read: batch 520L and 680L files return whole under default budget" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var buf_a: std.Io.Writer.Allocating = .init(arena);
    for (1..521) |i| try buf_a.writer.print("const a_{d:0>3} = {d};\n", .{ i, i });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = buf_a.written() });

    var buf_b: std.Io.Writer.Allocating = .init(arena);
    for (1..681) |i| try buf_b.writer.print("const b_{d:0>3} = {d};\n", .{ i, i });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.zig", .data = buf_b.written() });

    const c: unified_read.ReadContext = .{ .io = io, .root_path = root_path };
    const res = try unified_read.execute(arena, &c, .{ .paths = &.{ "a.zig", "b.zig" } });
    try testing.expectEqual(unified_read.ReadMode.batch, res.mode);
    try testing.expect(!res.truncated);
    try testing.expectEqual(@as(usize, 2), res.entries.len);
    try testing.expectEqual(@as(u32, 520), res.entries[0].last);
    try testing.expect(!res.entries[0].truncated);
    try testing.expectEqual(@as(u32, 680), res.entries[1].last);
    try testing.expect(!res.entries[1].truncated);
    try testing.expect(std.mem.find(u8, res.text, "[truncated") == null);
    try testing.expect(std.mem.find(u8, res.text, "outline=true") == null);

    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = io,
        .catalog = undefined,
    };
    const shown = try tool.capped(arena, "batch-whole", res.text);
    try testing.expect(shown.complete);
    try testing.expectEqualStrings(res.text, shown.text);

    // Tight budget cut note tells caller to read remaining paths individually, never outline=true.
    var tight = c;
    tight.max_output_bytes = 256;
    const cut = try unified_read.execute(arena, &tight, .{ .paths = &.{ "a.zig", "b.zig" } });
    try testing.expect(cut.truncated);
    try testing.expect(std.mem.find(u8, cut.text, "outline=true") == null);
    try testing.expect(std.mem.find(u8, cut.text, "individually with read{path=\"...\"") != null);
    try testing.expect(std.mem.find(u8, cut.text, "symbols{path=, body=true}") != null);
}

test "unified_read: batch byte, line, and ContextBudget caps stay under agent_tool.capped" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_path = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // Wide files: 3 x 600L (~90 KiB raw) exceed DEFAULT_BATCH_OUTPUT_BYTES (44 KiB).
    for ([_][]const u8{ "wide_a.zig", "wide_b.zig", "wide_c.zig" }) |name| {
        var buf: std.Io.Writer.Allocating = .init(arena);
        for (1..601) |i| {
            try buf.writer.print("const line_{d:0>3} = \"payload_alpha_beta_value\";\n", .{i});
        }
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = buf.written() });
    }
    // Tall short-line files: 3 x 750L = 2250 lines (> cap.OUT_LINES = 2000), ~22 KiB bytes.
    for ([_][]const u8{ "tall_a.zig", "tall_b.zig", "tall_c.zig" }) |name| {
        var buf: std.Io.Writer.Allocating = .init(arena);
        for (1..751) |_| try buf.writer.writeAll("x\n");
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = buf.written() });
    }

    var tool: AgentTool = .{
        .gpa = testing.allocator,
        .io = io,
        .catalog = undefined,
    };
    const c: unified_read.ReadContext = .{ .io = io, .root_path = root_path };

    // 1. Byte-bounded batch cuts per file and stays complete through agent_tool.capped().
    const wide = try unified_read.execute(arena, &c, .{
        .paths = &.{ "wide_a.zig", "wide_b.zig", "wide_c.zig" },
    });
    try testing.expect(wide.truncated);
    try testing.expect(wide.text.len <= output_cap.OUT_MAX);
    try testing.expect(std.mem.find(u8, wide.text, "[truncated: wide_a.zig") != null);
    const wide_shown = try tool.capped(arena, "batch-wide", wide.text);
    try testing.expect(wide_shown.complete);
    try testing.expectEqualStrings(wide.text, wide_shown.text);

    // 2. Line-bounded batch caps total lines <= DEFAULT_BATCH_TOTAL_LINES and is not mid-cut.
    const tall = try unified_read.execute(arena, &c, .{
        .paths = &.{ "tall_a.zig", "tall_b.zig", "tall_c.zig" },
    });
    try testing.expect(tall.truncated);
    const tall_lines = std.mem.count(u8, tall.text, "\n");
    try testing.expect(tall_lines <= unified_read.DEFAULT_BATCH_TOTAL_LINES);
    try testing.expect(tall_lines < output_cap.OUT_LINES);
    try testing.expect(std.mem.find(u8, tall.text, "[truncated: tall_a.zig") != null);
    const tall_shown = try tool.capped(arena, "batch-tall", tall.text);
    try testing.expect(tall_shown.complete);
    try testing.expectEqualStrings(tall.text, tall_shown.text);

    // 3. Windows under 180K give the default 44 KiB under each policy that has the room; a 200K
    // window shows a 60 KiB batch whole.
    const whole_paths = [_][]const u8{ "whole_a.zig", "whole_b.zig", "whole_c.zig" };
    for (whole_paths) |name| {
        var buf: std.Io.Writer.Allocating = .init(arena);
        for (1..401) |i| {
            try buf.writer.print("const line_{d:0>3} = \"payload_alpha_beta_value\";\n", .{i});
        }
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = buf.written() });
    }
    for ([_]struct { context_budget.BudgetInputs, u32 }{
        .{ .{ .context_window = 32_768 }, 44 * 1024 },
        .{ .{ .context_window = 128_000 }, 44 * 1024 },
        .{ .{ .context_window = 128_000, .policy = .dynamic_headroom }, 43_520 },
    }) |case| {
        const inputs, const batch_bytes = case;
        const guard = context_budget.WindowGuard.enter_with_budget(inputs);
        defer guard.exit();
        try testing.expectEqual(batch_bytes, context_budget.active().?.batch_read_max.bytes);
        // Two of the files (about 39 KiB) come whole; the third is over the limit.
        const two = try unified_read.execute(arena, &c, .{ .paths = whole_paths[0..2] });
        try testing.expect(!two.truncated);
        try testing.expect(two.text.len > 36 * 1024);
        const res = try unified_read.execute(arena, &c, .{ .paths = &whole_paths });
        try testing.expect(res.truncated);
        try testing.expect(res.text.len <= batch_bytes);
        try testing.expect((try tool.capped(arena, "batch-small", res.text)).complete);
    }
    for ([_]u64{ 200_000, 1_000_000 }) |window| {
        const guard = context_budget.WindowGuard.enter(window);
        defer guard.exit();
        const res = try unified_read.execute(arena, &c, .{ .paths = &whole_paths });
        try testing.expect(!res.truncated);
        try testing.expect(res.text.len > 60 * 1024);
        const shown = try tool.capped(arena, "batch-whole-large", res.text);
        try testing.expect(shown.complete);
        try testing.expectEqualStrings(res.text, shown.text);

        // 2250 short lines are over the default line limit and under the large one.
        const tall_whole = try unified_read.execute(arena, &c, .{
            .paths = &.{ "tall_a.zig", "tall_b.zig", "tall_c.zig" },
        });
        try testing.expect(!tall_whole.truncated);
        try testing.expect((try tool.capped(arena, "tall-large", tall_whole.text)).complete);

        // More than the large limit: the batch is cut per file, never by the tool.
        const over = try unified_read.execute(arena, &c, .{ .paths = &.{
            "wide_a.zig", "wide_b.zig", "wide_c.zig", "whole_a.zig", "whole_b.zig",
        } });
        try testing.expect(over.truncated);
        try testing.expect(over.text.len <= context_budget.BATCH_READ_LARGE.bytes);
        try testing.expect((try tool.capped(arena, "over-large", over.text)).complete);
    }

    // 4. Dynamic headroom clamps the batch to its inline budget, wide or tight.
    const large_in: context_budget.BudgetInputs = .{
        .context_window = 1_000_000,
        .policy = .dynamic_headroom,
        .ctx_tokens = 10_000,
    };
    const large_cb = context_budget.ContextBudget.for_budget(large_in);
    try testing.expect(large_cb.inline_code_bytes > unified_read.DEFAULT_BATCH_OUTPUT_BYTES);
    {
        const guard = context_budget.WindowGuard.enter_with_budget(large_in);
        defer guard.exit();
        const res = try unified_read.execute(arena, &c, .{
            .paths = &.{ "wide_a.zig", "wide_b.zig", "wide_c.zig" },
        });
        try testing.expect(res.truncated);
        try testing.expect(res.text.len <= large_cb.inline_code_bytes);
        try testing.expect(res.text.len <= context_budget.BATCH_READ_LARGE.bytes);
        const shown = try tool.capped(arena, "batch-large-cb", res.text);
        try testing.expect(shown.complete);
    }
    const tight_in: context_budget.BudgetInputs = .{
        .context_window = 200_000,
        .policy = .dynamic_headroom,
        .ctx_tokens = 148_000,
    };
    const tight_cb = context_budget.ContextBudget.for_budget(tight_in);
    try testing.expect(tight_cb.inline_code_bytes < unified_read.DEFAULT_BATCH_OUTPUT_BYTES);
    {
        const guard = context_budget.WindowGuard.enter_with_budget(tight_in);
        defer guard.exit();
        const res = try unified_read.execute(arena, &c, .{
            .paths = &.{ "wide_a.zig", "wide_b.zig", "wide_c.zig" },
        });
        try testing.expect(res.truncated);
        try testing.expect(res.text.len <= tight_cb.inline_code_bytes);
        const shown = try tool.capped(arena, "batch-tight-cb", res.text);
        try testing.expect(shown.complete);
    }
}
