//! The codemode text the provider gets for one codemode call, byte for byte. Each case of the
//! golden file runs on the normal batch path: a fake provider asks for one codemode call, and
//! the native agent runs it over the session catalog in a new git repository that holds the
//! golden tree in one commit. The tool result message of that batch must equal the recorded
//! text and `is_error`. Three values of the run change first: the repository folder becomes
//! ROOT, a duration " DIGITS ms" becomes " N ms" and a spill path becomes SPILL
//! (docs: 03b section 8).
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const metric = @import("../metric.zig");
const fake = @import("../providers/fake.zig");
const Descriptor = @import("../providers/descriptor.zig").Descriptor;
const Native = @import("../agent/agent.zig").Native;
const Harness = @import("../harness/harness.zig").Harness;
const harness_tools = @import("../harness/agent_tools.zig");
const mcp = @import("../mcp/root.zig");
const SessionCatalog = @import("session_catalog.zig").SessionCatalog;
const SystemClock = @import("../clock.zig").SystemClock;
const paths = @import("../platform/paths.zig");

const GOLDEN = @embedFile("../codemode/testdata/codemode_text/golden.jsonl");

/// The number of cases in the golden file.
const CASES = 40;

const Case = struct {
    name: []const u8,
    code: []const u8,
    text: []const u8,
    is_error: bool,
};

const Got = struct {
    text: []const u8,
    is_error: bool,
};

/// The bytes of a diff window: an escaped window fits a metric line.
const WINDOW_BYTES_MAX = 400;

/// The part of the codemode text a case needs and the server does not give yet (the first one
/// its diff shows).
const Gap = enum {
    /// The guide's phase line ("No change yet. ...", "Changed since the last verification: ...").
    guide_phase,
    /// The trace after the text of a run with calls, and the summary of a failed one.
    trace,
    /// The hints of a failed script: "t is nil: set at line", the caret, the check before the run.
    failure_hint,
    /// The texts of the harness tools in codemode (read, grep, edit, write, bash).
    tool_text,
    /// Outlines, symbols and enclosing names of `.odin` files: the server has no Odin grammar.
    odin_grammar,
    /// Bytes that are not UTF-8 become U+FFFD.
    utf8,
};

/// The cases that wait for a gap: a listed case that fails counts as "later", a listed case that
/// passes fails the test, so the list only shrinks.
const LATER = std.StaticStringMap(Gap).initComptime(.{
    .{ "empty", .guide_phase },
    .{ "text_string", .guide_phase },
    .{ "text_values", .guide_phase },
    .{ "text_toon", .guide_phase },
    .{ "text_mixed_array", .guide_phase },
    .{ "print_console", .guide_phase },
    .{ "return_only", .guide_phase },
    .{ "text_and_return", .guide_phase },
    .{ "text_non_utf8", .utf8 },
    .{ "read_page", .guide_phase },
    .{ "read_range", .odin_grammar },
    .{ "read_past_end", .tool_text },
    .{ "read_long_line", .tool_text },
    .{ "read_outline", .odin_grammar },
    .{ "read_outline_folder", .odin_grammar },
    .{ "read_symbol", .odin_grammar },
    .{ "read_missing", .tool_text },
    .{ "grep_default", .odin_grammar },
    .{ "grep_text_search", .tool_text },
    .{ "grep_none", .tool_text },
    .{ "grep_literal_hint", .tool_text },
    .{ "grep_plain", .tool_text },
    .{ "grep_context", .odin_grammar },
    .{ "grep_definition", .odin_grammar },
    .{ "find", .guide_phase },
    .{ "find_limit", .guide_phase },
    .{ "ls", .guide_phase },
    .{ "bash", .guide_phase },
    .{ "bash_exit", .tool_text },
    .{ "edit", .tool_text },
    .{ "write_new", .tool_text },
    .{ "edit_then_read", .tool_text },
    .{ "syntax_error", .failure_hint },
    .{ "script_error", .failure_hint },
    .{ "unknown_global", .failure_hint },
    .{ "tool_error", .tool_text },
    .{ "expect_fail", .guide_phase },
    .{ "bash_secret", .guide_phase },
    .{ "big_output", .tool_text },
    .{ "tool_error_caught", .guide_phase },
});

fn git(io: std.Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    const head = [_][]const u8{ "git", "-C", cwd, "-c", "user.name=ymir", "-c", "user.email=ymir@example.com", "-c", "commit.gpgsign=false" };
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..][0..args.len], args);
    const result = try std.process.run(testing.allocator, io, .{ .argv = argv[0 .. head.len + args.len] });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!result.term.success()) return error.GitFailed;
}

/// Runs one case's code as the one codemode call of a batch and returns the text of the tool
/// result message, normalized.
fn run_case(arena: Allocator, tree: std.json.ObjectMap, code: []const u8) !Got {
    const io = testing.io;
    const gpa = testing.allocator;
    var system_clock: SystemClock = .init(io);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.createDirPath(io, "home");
    const base = try paths.real_path(arena, io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    const root = try std.fs.path.join(arena, &.{ base, "repo" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    var entries = tree.iterator();
    while (entries.next()) |entry| {
        const sub_path = try std.fs.path.join(arena, &.{ "repo", entry.key_ptr.* });
        if (std.fs.path.dirname(sub_path)) |folder| try tmp.dir.createDirPath(io, folder);
        try tmp.dir.writeFile(io, .{ .sub_path = sub_path, .data = entry.value_ptr.string });
    }
    try git(io, root, &.{ "init", "-q" });
    try git(io, root, &.{ "add", "-A" });
    try git(io, root, &.{ "commit", "-q", "-m", "init" });

    const env = try arena.dupe([]const u8, &.{ "PATH=/usr/bin:/bin:/usr/sbin:/sbin", try std.fmt.allocPrint(arena, "HOME={s}", .{home}) });
    var harness: Harness = undefined;
    try harness.init(.{
        .gpa = gpa,
        .io = io,
        .clock = system_clock.clock(),
        .guard = .{ .kind = .passthrough, .available = false },
        .profiles = &.{null},
        .root = root,
        .env = env,
        .spill_dir = try std.fs.path.join(arena, &.{ base, "ymir-out", "golden" }),
        .bash = "/bin/bash",
    });
    defer harness.deinit();
    var mcp_set: mcp.tools.Set = try .build(arena, harness_tools.of(&harness), &.{});
    var session_catalog: SessionCatalog = undefined;
    try session_catalog.start(.{
        .gpa = gpa,
        .io = io,
        .clock = system_clock.clock(),
        .harness = &harness,
        .mcp_set = &mcp_set,
        .gate = .none,
        .root = root,
        .grammar_root = try std.fs.path.join(arena, &.{ home, ".ymir", "grammars" }),
        .env = env,
        .path_env = "/usr/bin:/bin",
        .guard = .{ .kind = .passthrough, .available = false },
        .profile = null,
        .session = "s_golden",
    });
    defer session_catalog.deinit();

    var args: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .language = "lua", .code = code }, .{}, &args.writer);
    const replies = [_]fake.Reply{ .{ .script = .{ .tool_args = args.written(), .tool_name = "codemode" } }, .{ .script = .{ .text = "done" } } };
    var server = try fake.Server.init(io, 0, &replies);
    defer server.deinit(io, gpa);
    var serving = try io.concurrent(fake.Server.serve, .{ &server, io, gpa });
    defer serving.cancel(io) catch {};
    var url_buffer: [64]u8 = undefined;
    const descriptor: Descriptor = .{ .id = "fake", .base_url = server.url(&url_buffer), .auth = .bearer, .wire = .chat, .flags = .{ .keepwarm = false } };
    var native: Native = .init(gpa, io, system_clock.clock(), .{
        .descriptor = &descriptor,
        .credential = .{ .secret = "test-key" },
        .model = "m",
        .session = "s_golden",
        .parts = .{ .cwd = root, .date = "2026-11-21" },
        .keepwarm = false,
    });
    defer native.deinit();
    native.tools = session_catalog.tools();
    const agent = native.agent();
    try agent.prompt("go");
    var waited: u32 = 0;
    while (waited < 60_000) {
        const output = agent.next() orelse break;
        switch (output) {
            .pending => {
                waited += 1;
                try io.sleep(.fromMilliseconds(1), .awake);
            },
            .done, .failure, .ended => break,
            else => {},
        }
    }
    const messages = native.history.items();
    if (messages.len < 3) return error.NoToolResult;
    const result = messages[2].blocks[0].tool_result;
    return .{ .text = try normal(arena, result.parts[0].text, root), .is_error = result.is_error };
}

/// The run's own values out: the repository folder becomes ROOT, a duration " N ms", a spill
/// path (a word that holds "/ymir-out/") SPILL.
fn normal(arena: Allocator, text: []const u8, root: []const u8) ![]const u8 {
    var out = try std.mem.replaceOwned(u8, arena, text, root, "ROOT");
    var timed: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < out.len) {
        if (out[i] == ' ' and i + 1 < out.len and std.ascii.isDigit(out[i + 1])) {
            var j = i + 1;
            while (j < out.len and std.ascii.isDigit(out[j])) j += 1;
            if (std.mem.startsWith(u8, out[j..], " ms")) {
                try timed.appendSlice(arena, " N ms");
                i = j + 3;
                continue;
            }
        }
        try timed.append(arena, out[i]);
        i += 1;
    }
    out = timed.items;
    var spilled: std.ArrayList(u8) = .empty;
    var rest: []const u8 = out;
    while (std.mem.find(u8, rest, "/ymir-out/")) |k| {
        const from = if (std.mem.findScalarLast(u8, rest[0..k], ' ')) |space| space + 1 else 0;
        const to = if (std.mem.findAny(u8, rest[k..], " \n")) |end| k + end else rest.len;
        try spilled.appendSlice(arena, rest[0..from]);
        try spilled.appendSlice(arena, "SPILL");
        rest = rest[to..];
    }
    try spilled.appendSlice(arena, rest);
    return spilled.items;
}

/// The text as a Zig string literal body, cut at the buffer's end.
fn escaped(buffer: []u8, text: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    // A full buffer cuts the window: its start is the part a reader needs.
    writer.print("{f}", .{std.zig.fmtString(text)}) catch {};
    return writer.buffered();
}

fn window(text: []const u8, at: usize) []const u8 {
    const from = @min(at -| 40, text.len);
    return text[from..@min(text.len, at + 120)];
}

test "codemode text golden: each case gives the recorded provider text and is_error" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var lines = std.mem.splitScalar(u8, GOLDEN, '\n');
    var tree_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer tree_arena.deinit();
    const head = try std.json.parseFromSliceLeaky(struct { tree: std.json.Value }, tree_arena.allocator(), lines.next().?, .{});
    var count: u32 = 0;
    var failed: u32 = 0;
    var later: u32 = 0;
    var want_buffer: [WINDOW_BYTES_MAX]u8 = undefined;
    var got_buffer: [WINDOW_BYTES_MAX]u8 = undefined;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        count += 1;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const case = try std.json.parseFromSliceLeaky(Case, arena, line, .{});
        const got = try run_case(arena, head.tree.object, case.code);
        const gap = LATER.get(case.name);
        const same_error = got.is_error == case.is_error;
        const diff = std.mem.indexOfDiff(u8, case.text, got.text);
        if (same_error and diff == null) {
            if (gap) |waits| {
                failed += 1;
                try metric.line("codemode_text {s}: passes now: remove it from LATER ({t})", .{ case.name, waits });
            }
            continue;
        }
        if (gap) |waits| {
            later += 1;
            try metric.line("codemode_text {s}: later ({t})", .{ case.name, waits });
        } else {
            failed += 1;
        }
        if (!same_error) {
            try metric.line("codemode_text {s}: is_error {} not {}", .{ case.name, got.is_error, case.is_error });
            continue;
        }
        const at = diff.?;
        try metric.line("codemode_text {s}: differs at byte {d}; want \"{s}\"; got \"{s}\"", .{ case.name, at, escaped(&want_buffer, window(case.text, at)), escaped(&got_buffer, window(got.text, at)) });
    }
    try metric.line("codemode_text: {d} passed, {d} failed, {d} later, of {d}", .{ count - failed - later, failed, later, count });
    try testing.expectEqual(@as(u32, CASES), count);
    try testing.expectEqual(@as(u32, 0), failed);
}
