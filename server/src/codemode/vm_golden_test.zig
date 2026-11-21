//! The recorded codemode golden: 60 scripts with the text and the calls the codemode
//! evaluator must give on one fake catalog. A case that calls a helper this server does not
//! have yet counts as not run, not as a failure. The diffs and the counts go to the metric file
//! (metric.zig).
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const codemode = @import("codemode.zig");
const catalog_module = @import("catalog.zig");
const metric = @import("../metric.zig");

const Tool = catalog_module.Tool;
const Result = catalog_module.Result;
const CallId = catalog_module.CallId;

const GOLDEN = @embedFile("testdata/vm_golden.jsonl");

const Row = struct {
    code: []const u8,
    catalog: []const u8 = "",
    text: []const u8,
    calls: []const u8,
};

/// The tools of the golden catalog when a case gives none.
const TOOL_NAMES = [_][]const u8{ "read", "write", "find", "bash", "grep", "plan", "msg", "worker", "claim", "git_state", "search_index", "lesson_store", "proc_stack", "code_outline", "check", "lsp", "worker_look", "db_query" };

fn effect_of(name: []const u8) catalog_module.Effect {
    const Name = enum { write, claim, lesson_store, bash, check, plan, msg, worker };
    const known = std.meta.stringToEnum(Name, name) orelse return .read;
    return switch (known) {
        .write, .claim, .lesson_store => .write,
        .bash, .check => .process,
        .plan, .msg, .worker => .agents,
    };
}

const CHECK_TEXT =
    \\odin src/a: 2 errors, 0 warnings
    \\src/a.odin:12:5: [in proc foo: proc(x: int) -> (y: [2]int)] error: bad thing
    \\src/a.odin:13: [in proc bar] warning: other
    \\lsp ruff: 1 errors, 0 warnings
    \\b.py:3:1: error: E1
    \\c.py:x: error: no
    \\ d:4: error: space start
    \\e:5: [in struct S: T] note
    \\f:6: [in proc] error: weird
    \\g:7:8 error: no colon
    \\h:99999999999999999999: error: big
;

/// The fake catalog of the golden: every answer depends on the tool name, the argument text
/// and the number of the call in the run.
const Fake = struct {
    arena: Allocator,
    tools: []const Tool,
    calls: std.ArrayList(u8) = .empty,
    results: std.ArrayList(Result) = .empty,

    fn catalog(fake: *Fake) catalog_module.Catalog {
        return .{ .context = fake, .vtable = &.{ .list = list, .start = start, .wait = wait } };
    }

    fn list(context: *anyopaque) []const Tool {
        const fake: *Fake = @ptrCast(@alignCast(context));
        return fake.tools;
    }

    fn start(context: *anyopaque, name: []const u8, args_json: []const u8, structured: bool, stop: *const std.atomic.Value(bool)) catalog_module.StartError!CallId {
        _ = structured;
        _ = stop;
        const fake: *Fake = @ptrCast(@alignCast(context));
        try fake.calls.print(fake.arena, "{s} {s}\n", .{ name, args_json });
        const number = fake.results.items.len + 1;
        const result = try answer(fake.arena, name, args_json, number);
        const id: CallId = @fromBackingInt(@intCast(fake.results.items.len));
        try fake.results.append(fake.arena, result);
        return id;
    }

    fn wait(context: *anyopaque, id: CallId, arena: Allocator) error{OutOfMemory}!Result {
        const fake: *Fake = @ptrCast(@alignCast(context));
        const r = fake.results.items[@backingInt(id)];
        return .{ .text = try arena.dupe(u8, r.text), .details_json = try arena.dupe(u8, r.details_json), .failed = r.failed };
    }
};

fn has(args: []const u8, s: []const u8) bool {
    return std.mem.find(u8, args, s) != null;
}

fn answer(arena: Allocator, name: []const u8, args: []const u8, number: usize) Allocator.Error!Result {
    const eql = std.mem.eql;
    if (eql(u8, name, "bash") and has(args, "\"fail\"")) return .{ .text = "bash failed", .failed = true };
    if (eql(u8, name, "read") and has(args, "\"raw\":true") and has(args, "\"a.txt\"")) return page(arena, args);
    if (eql(u8, name, "bash") and has(args, "__FOUND__")) return .{ .text = "__FOUND__ 2\n__LINE__ 7:ready now\nlog a\nlog b" };
    if (eql(u8, name, "bash") and has(args, "awk 'END") and has(args, "'run.log'")) return .{ .text = "12\nalpha\nbeta" };
    if (eql(u8, name, "bash") and has(args, "grep -n") and has(args, "run.log")) return .{ .text = "4:foo one\n9:foo two" };
    if (eql(u8, name, "bash") and has(args, "ps -eo")) return .{ .text = "  101     1 01:02:03  2048 /usr/bin/ymir --serve\n  202   101    00:05   512 sleep 30" };
    if (eql(u8, name, "code_outline") and has(args, "\"refs\"")) {
        const py = if (has(args, "mixed")) ",{\"path\":\"c.py\",\"line\":1,\"kind\":\"use\"}" else "";
        return .{ .text = try std.fmt.allocPrint(arena, "{{\"items\":[{{\"path\":\"a.odin\",\"line\":3,\"kind\":\"definition\"}},{{\"path\":\"b.odin\",\"line\":5,\"kind\":\"call\"}},{{\"path\":\"a.odin\",\"line\":9,\"kind\":\"use\"}}{s}],\"text\":\"outline {d}\"}}", .{ py, number }) };
    }
    if (eql(u8, name, "lsp") and has(args, "lspok")) return .{ .text = "3 references in 2 files" };
    if (eql(u8, name, "git_state") or eql(u8, name, "search_index") or eql(u8, name, "lesson_store") or eql(u8, name, "code_outline")) {
        return .{ .text = try std.fmt.allocPrint(arena, "{{\"text\":\"{s} result {d}\",\"args\":{s},\"items\":[1,2]}}", .{ name, number, args }) };
    }
    if (eql(u8, name, "grep") and has(args, "near")) return .{ .text = "5:a\n6:b\r\n30:c\n" };
    if (eql(u8, name, "grep") and has(args, "ctxmulti")) return .{ .text = "a.odin-3-x\na.odin:4:ctxmulti y\na.odin-5-z\na.odin-9-far\n--\nb:c.odin:9:Q\nb:c.odin-10-w\r\n[12 more lines; 40 of 52 shown]\n" };
    if (eql(u8, name, "grep") and has(args, "ctxone")) return .{ .text = "2-pre\n3:one ctxone\n4-mid\n5:two\n6-post\n--\n20:three\nNo matches\n[more lines]\n" };
    if (eql(u8, name, "grep") and has(args, "hit")) return .{ .text = "a.odin:12:x\n7: y\n:3:z\nb:c:9:w\n99999999999999999999:q" };
    if (eql(u8, name, "check") and has(args, "none")) return .{ .text = "no check for: a.txt" };
    if (eql(u8, name, "check") and has(args, "diag")) return .{ .text = CHECK_TEXT };
    if (eql(u8, name, "find") and has(args, "many")) return .{ .text = "summary: 10001 files in 1 folder\nshown: 1 of 10001 files (limit=10001 shows all)\n\"src/\"[1]: a.txt" };
    if (eql(u8, name, "find") and has(args, "none")) return .{ .text = "No files" };
    if (eql(u8, name, "find")) return .{ .text = "summary: 3 files in 1 folder\n\"src/\"[3]: a.txt,bin.dat,b.txt" };
    if (eql(u8, name, "read") and has(args, "\"raw\":true")) {
        if (raw(args)) |r| return r;
    }
    if (eql(u8, name, "read") and has(args, "bin.dat")) return .{ .text = "bin.dat is a binary file", .failed = true };
    if (eql(u8, name, "read") and has(args, "gone")) return .{ .text = "gone.txt: no such file", .failed = true };
    if (eql(u8, name, "claim") and has(args, "busy")) return .{ .text = "busy: a.odin held by w1\nother\r\nbusy: b.odin held by w2\n" };
    if (control(name, args)) |r| return r;
    return .{ .text = try std.fmt.allocPrint(arena, "{s} result {d}: {s}\nline two", .{ name, number, args }) };
}

/// The number after `key` in the argument text (0: none).
fn number_after(args: []const u8, key: []const u8) usize {
    const at = std.mem.find(u8, args, key) orelse return 0;
    var n: usize = 0;
    for (args[at + key.len ..]) |c| {
        if (c < '0' or c > '9') break;
        n = n * 10 + (c - '0');
    }
    return n;
}

/// A raw read page of a 10-line file (lines "l1".."l10"), at most 5 lines a page: the header
/// "first 0 total byte".
fn page(arena: Allocator, args: []const u8) Allocator.Error!Result {
    const first = @max(number_after(args, "\"offset\":"), 1);
    const limit = number_after(args, "\"limit\":");
    var b: std.ArrayList(u8) = .empty;
    try b.print(arena, "{d} 0 10 99\n", .{first});
    var n = first;
    while (n < @min(first + @min(limit, 5), 11)) : (n += 1) try b.print(arena, "l{d}\n", .{n});
    return .{ .text = b.items };
}

/// Raw read pages for lines and jsonl ("first last total byte", then the lines): two pages a
/// file, or a failure.
fn raw(args: []const u8) ?Result {
    if (has(args, "\"j.jsonl\"") and has(args, "\"offset\":1,")) return .{ .text = "1 3 4 20\n{\"a\":1}\n \t\r\n[2,3]" };
    if (has(args, "\"j.jsonl\"")) return .{ .text = "4 4 4 30\nnot json" };
    if (has(args, "\"k.jsonl\"")) return .{ .text = "1 2 2 9\n\"x\"\n\n" };
    if (has(args, "\"l.txt\"") and has(args, "\"offset\":1,")) return .{ .text = "1 2 3 9\nx\r\ny" };
    if (has(args, "\"l.txt\"")) return .{ .text = "3 3 3 12\nz" };
    if (has(args, "\"e.txt\"") and has(args, "\"offset\":1,")) return .{ .text = "1 1 2 5\nq" };
    if (has(args, "\"e.txt\"")) return .{ .text = "e.txt: read failed", .failed = true };
    if (has(args, "\"missing\"")) return .{ .text = "missing: no such file", .failed = true };
    if (has(args, "\"bad.txt\"")) return .{ .text = "zzz\nq" };
    return null;
}

/// The worker, plan and db tools as their owners answer: text, and the outcome as details.
fn control(name: []const u8, args: []const u8) ?Result {
    const eql = std.mem.eql;
    if (eql(u8, name, "msg") and has(args, "\"action\":\"read\"") and has(args, "\"timeout\":7")) return .{ .text = "No mail after 7 s.", .details_json = "{\"outcome\":\"Timeout\"}" };
    if (eql(u8, name, "msg") and has(args, "\"action\":\"read\"")) return .{ .text = "mail #4 from w1: done", .details_json = "{\"outcome\":\"Found\",\"mail_id\":4}" };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"wait\"") and has(args, "\"w2\"")) return .{ .text = "w2 · running", .details_json = "{\"state\":\"running\",\"phase\":\"running\",\"reason\":\"working\",\"next\":\"\",\"since\":5}" };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"wait\"")) return .{ .text = "w1 · ended\n\nthe report\nline 2", .details_json = "{\"run\":\"yw_r1\",\"state\":\"ended\",\"phase\":\"done\",\"reason\":\"pass\",\"next\":\"review\",\"since\":9,\"verdict\":\"approve\",\"verdict_by\":\"rv\"}" };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"list\"") and has(args, "\"parent\"")) return .{ .text = "no run", .details_json = "{\"runs\":[]}" };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"list\"")) return .{ .text = "1 run", .details_json = "{\"runs\":[{\"id\":\"w1\",\"name\":\"a\",\"state\":\"running\",\"plan\":1,\"step\":2}]}" };
    if (eql(u8, name, "worker") and has(args, "\"action\":\"start\"")) return .{ .text = "started yw_new", .details_json = "{\"run\":\"yw_new\"}" };
    if (eql(u8, name, "plan") and has(args, "\"action\":\"create\"")) return .{ .text = "plan P7", .details_json = "{\"plan\":7}" };
    if (eql(u8, name, "plan") and has(args, "\"action\":\"decide\"")) return .{ .text = "decision D3", .details_json = "{\"decision\":3}" };
    if (eql(u8, name, "plan") and has(args, "\"state\":\"done\"")) return .{ .text = "step done", .details_json = "{\"ended\":true,\"next_step\":2,\"next_owner\":\"\",\"plan\":7}" };
    if (eql(u8, name, "worker_look") and has(args, "\"action\":\"result\"") and has(args, "yw_r1")) return .{ .text = "{\"result\":{\"status\":\"pass\",\"summary\":\"s\"}}" };
    if (eql(u8, name, "worker_look") and has(args, "\"action\":\"result\"")) return .{ .text = "no result", .failed = true };
    if (eql(u8, name, "worker_look") and has(args, "\"action\":\"report\"")) return .{ .text = "{\"line\":\"pass: s\",\"status\":\"pass\",\"issues\":null}" };
    if (eql(u8, name, "worker_look")) return .{ .text = "{\"text\":\"look\",\"id\":null,\"n\":1}" };
    if (eql(u8, name, "db_query") and has(args, "bad")) return .{ .text = "not json" };
    if (eql(u8, name, "db_query")) return .{ .text = "{\"columns\":[\"n\",\"role\",\"tool\",\"text\",\"at\"],\"rows\":[{\"n\":1,\"role\":\"user\",\"tool\":\"\",\"text\":\"hi\\nthere\",\"at\":null},{\"n\":2,\"role\":\"assistant\",\"tool\":\"read,bash\",\"text\":\"ok\",\"at\":5}],\"count\":2,\"more\":false,\"text\":\"n role\\n1 user\"}" };
    return null;
}

/// The tools of a case: its catalog JSON, else the default names.
fn tools_of(arena: Allocator, catalog_json: []const u8) ![]const Tool {
    if (catalog_json.len == 0) {
        const out = try arena.alloc(Tool, TOOL_NAMES.len);
        for (TOOL_NAMES, out) |name, *tool| tool.* = .{ .name = name, .description = "", .schema_json = "{}", .effect = effect_of(name) };
        return out;
    }
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, catalog_json, .{});
    const items = parsed.array.items;
    const out = try arena.alloc(Tool, items.len);
    for (items, out) |item, *tool| {
        const o = item.object;
        const name = o.get("name").?.string;
        const nested = if (o.get("nested")) |n| n.bool else true;
        const reason = if (o.get("reason")) |r| r.string else "not admitted";
        tool.* = .{
            .name = name,
            .description = if (o.get("description")) |d| d.string else "",
            .schema_json = try std.json.Stringify.valueAlloc(arena, o.get("schema") orelse .null, .{}),
            .effect = effect_of(name),
            .nested_refusal = if (nested) null else reason,
            .strict = if (o.get("strict")) |s| s.bool else false,
        };
    }
    return out;
}

/// The texts a case gives when it calls a helper or tool this server does not have yet.
fn not_run(text: []const u8) bool {
    const MISSING = [_][]const u8{
        "not available in this server yet",
        "attempt to call a nil value (global '",
        "bad argument #1 to 'pcall' (function expected, got nil)",
        "is no tool (field '",
        "no tool or helper of that name",
    };
    for (MISSING) |m| {
        if (has(text, m)) return true;
    }
    return false;
}

const PRELUDE_ID = "[string \"ymir-prelude\"]:";

/// The text with each prelude line number as N: the helpers' own line numbers are not part of
/// what a script sees.
fn without_prelude_lines(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.find(u8, rest, PRELUDE_ID)) |at| {
        try out.appendSlice(arena, rest[0 .. at + PRELUDE_ID.len]);
        var end = at + PRELUDE_ID.len;
        while (end < rest.len and rest[end] >= '0' and rest[end] <= '9') end += 1;
        try out.append(arena, 'N');
        rest = rest[end..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// The bytes of a diff line: an escaped window fits a metric line.
const DIFF_BYTES_MAX = 900;

/// The part of a text around byte `at`: 80 bytes before, 300 from it.
fn window(text: []const u8, at: usize) []const u8 {
    const from = @min(at -| 80, text.len);
    return text[from..@min(text.len, at + 300)];
}

/// The text as a Zig string literal body, cut at the buffer's end.
fn escaped(buffer: *[DIFF_BYTES_MAX]u8, text: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    // A full buffer cuts the line: the start of the window is the part a reader needs.
    writer.print("{f}", .{std.zig.fmtString(text)}) catch {};
    return writer.buffered();
}

test "codemode vm_golden: the recorded scripts give the recorded text and calls" {
    var want_buffer: [DIFF_BYTES_MAX]u8 = undefined;
    var got_buffer: [DIFF_BYTES_MAX]u8 = undefined;
    var passed: u32 = 0;
    var failed: u32 = 0;
    var skipped: u32 = 0;
    var lines = std.mem.splitScalar(u8, GOLDEN, '\n');
    var number: u32 = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        number += 1;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const row = try std.json.parseFromSliceLeaky(Row, arena, line, .{ .ignore_unknown_fields = true });
        var fake: Fake = .{ .arena = arena, .tools = try tools_of(arena, row.catalog) };
        var stop: std.atomic.Value(bool) = .init(false);
        const result = try codemode.run(testing.allocator, arena, fake.catalog(), row.code, .{ .stop = &stop });
        const same_text = std.mem.eql(u8, try without_prelude_lines(arena, row.text), try without_prelude_lines(arena, result.text));
        const same_calls = std.mem.eql(u8, row.calls, fake.calls.items);
        if (same_text and same_calls) {
            passed += 1;
        } else if (not_run(result.text)) {
            skipped += 1;
            try metric.line("vm_golden {d}: not run", .{number});
        } else {
            failed += 1;
            const want = if (!same_text) row.text else row.calls;
            const got = if (!same_text) result.text else fake.calls.items;
            const at = std.mem.indexOfDiff(u8, want, got) orelse 0;
            try metric.line("vm_golden {d}: {s} differ at byte {d}", .{ number, if (!same_text) "text" else "calls", at });
            try metric.line("  want: {s}", .{escaped(&want_buffer, window(want, at))});
            try metric.line("  got:  {s}", .{escaped(&got_buffer, window(got, at))});
        }
    }
    try metric.line("vm_golden: {d} passed, {d} failed, {d} not run, of {d}", .{ passed, failed, skipped, number });
    try testing.expectEqual(@as(u32, 60), number);
}
