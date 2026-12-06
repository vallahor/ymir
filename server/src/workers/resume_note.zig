//! The resume note: when an end leads to a resume, the next prompt says what the host knows of
//! that end from its own data, so the run checks it before it goes on. No model writes it.
//! The actor writes its head when it sets the resume (`head`): the end, its cause and its error.
//! The runner adds what it reads at its start (`write`): the plan step, the branch's commits
//! ahead of its base, the worktree's uncommitted files, and the last tool call and the last
//! check call in its transcript.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = std.Io.Writer;
const run_module = @import("run.zig");
const git_facts = @import("git_facts.zig");
const risk_review = @import("risk_review.zig");
const transcript = @import("../agent/transcript.zig");

const Run = run_module.Run;

/// Bytes of a quoted line at most.
pub const LINE_BYTES_MAX = 200;
/// The newest transcript rows read for the last tool call and the last check.
pub const ROWS_MAX = 200;

const HEAD = "[resume note] Your last run ended: ";
const FOOT = "\nCheck these claims on the worktree before you go on; do not redo finished work.";

pub const Error = error{ OutOfMemory, WriteFailed };

/// The note's first line for an end in `state` with `cause` and the error `message`. Owned by
/// `gpa`.
pub fn head(
    gpa: Allocator,
    state: run_module.State,
    cause: run_module.EndCause,
    message: []const u8,
) error{OutOfMemory}![]u8 {
    assert(state.terminal());
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    head_write(&out.writer, state, cause, message) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn head_write(
    w: *Writer,
    state: run_module.State,
    cause: run_module.EndCause,
    message: []const u8,
) Writer.Error!void {
    try w.print(HEAD ++ "{t}", .{state});
    // A cause with the name of the state says nothing more.
    const same = switch (cause) {
        .none => true,
        .done => state == .done,
        .cancelled => state == .cancelled,
        else => false,
    };
    if (!same) try w.print(" ({t})", .{cause});
    if (state != .done and message.len > 0) {
        try w.writeAll(": ");
        try clip_write(w, Run.first_line(message));
    }
    try w.writeByte('.');
}

/// The whole note of `run` (its head is `run.note`), in `arena`: the head, then the facts read
/// now from its worktree and from `log`, its transcript, plus the open user requests `ledger`.
pub fn text(
    arena: Allocator,
    io: Io,
    run: *const Run,
    log: transcript.Log,
    ledger: []const u8,
) Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try write(&out.writer, arena, io, run, log, ledger);
    return out.written();
}

pub fn write(
    w: *Writer,
    arena: Allocator,
    io: Io,
    run: *const Run,
    log: transcript.Log,
    ledger: []const u8,
) Error!void {
    assert(run.note.len > 0);
    try w.writeAll(run.note);
    if (run.plan > 0) try w.print("\n- Plan {d} step {d}.", .{ run.plan, run.step });
    if (run.wt_path.len > 0 and path_exists(io, run.wt_path)) {
        try worktree_write(w, arena, io, run);
    } else if (run.worktree and run.wt_path.len == 0) try w.writeAll("\n- No worktree yet.");
    const seen = try transcript_read(arena, log);
    // The call a death cut may not be in the transcript yet.
    const tool = if (run.note_tool.len > 0) run.note_tool else seen.tool;
    if (tool.len > 0) {
        try w.print("\n- Last tool call: {s}", .{tool});
        const tail = std.mem.trim(u8, run.note_tail, " \t\r\n");
        if (tail.len > 0) {
            try w.writeAll("; its output ended: ");
            try clip_write(w, last_line(tail));
        }
        try w.writeByte('.');
    }
    if (seen.check.len > 0) try w.print("\n- Last check: {s}", .{seen.check});
    try w.writeAll(FOOT);
    if (ledger.len > 0) {
        try w.writeAll("\n\n");
        try w.writeAll(ledger);
    }
}

/// Shared existence check for worktree and checkout folders.
pub fn path_exists(io: Io, path: []const u8) bool {
    if (path.len == 0) return false;
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Worktree and git facts read once and shared by the resume note and handoff packet.
pub const WorktreeInfo = struct {
    facts: git_facts.GitFacts = .{},
    branch: []const u8 = "",
    base: []const u8 = "",
    ahead_text: []const u8 = "",
    ahead: ?u32 = null,
    head_line: []const u8 = "",
    uncommitted: []const []const u8 = &.{},
    uncommitted_more: u32 = 0,
};

/// Reads git facts, ahead count against `base_hint`, optional head commit line, and up to
/// `uncommitted_max` uncommitted file paths from `cwd`. Returns null when `cwd` is absent or
/// is not a git checkout.
pub fn worktree_read(
    arena: Allocator,
    io: Io,
    cwd: []const u8,
    branch_hint: []const u8,
    base_hint: []const u8,
    uncommitted_max: u32,
) error{OutOfMemory}!?WorktreeInfo {
    if (!path_exists(io, cwd)) return null;
    const facts = (try git_facts.read_with_base(arena, io, cwd, base_hint)) orelse return null;
    const base = if (base_hint.len > 0) base_hint else facts.base;
    const branch = if (branch_hint.len > 0) branch_hint else facts.branch;
    var info: WorktreeInfo = .{
        .facts = facts,
        .branch = branch,
        .base = base,
        .ahead = facts.ahead,
    };
    if (branch.len > 0 and base.len > 0) {
        const range = try arena.print("{s}..HEAD", .{base});
        const count_args = [_][]const u8{ "rev-list", "--count", range };
        if (try risk_review.git(arena, io, cwd, &count_args)) |raw| {
            const ahead = std.mem.trim(u8, raw, " \t\r\n");
            info.ahead_text = ahead;
            info.ahead = std.fmt.parseInt(u32, ahead, 10) catch info.ahead;
            if (!std.mem.eql(u8, ahead, "0")) {
                const log_args = [_][]const u8{ "log", "-1", "--format=%h %s" };
                const last = try risk_review.git(arena, io, cwd, &log_args) orelse "";
                info.head_line = std.mem.trim(u8, last, " \t\r\n");
            }
        }
    }
    if (uncommitted_max > 0 and (facts.dirty orelse 0) > 0) {
        if (try risk_review.git(arena, io, cwd, &.{ "status", "--porcelain" })) |status| {
            var paths: std.ArrayList([]const u8) = .empty;
            var lines = std.mem.tokenizeAny(u8, status, "\r\n");
            while (lines.next()) |line| {
                const path = porcelain_path(line);
                if (path.len == 0) continue;
                if (paths.items.len < uncommitted_max) {
                    try paths.append(arena, path);
                } else {
                    info.uncommitted_more +|= 1;
                }
            }
            info.uncommitted = paths.items;
        }
    }
    return info;
}

fn porcelain_path(line: []const u8) []const u8 {
    if (line.len < 4) return "";
    const rest = std.mem.trim(u8, line[3..], " \t\r");
    if (std.mem.find(u8, rest, " -> ")) |at| {
        return std.mem.trim(u8, rest[at + 4 ..], " \t\r");
    }
    return rest;
}

/// The branch's commits ahead of its base and the worktree's uncommitted files.
fn worktree_write(w: *Writer, arena: Allocator, io: Io, run: *const Run) Error!void {
    const info = (try worktree_read(
        arena,
        io,
        run.wt_path,
        run.wt_branch,
        run.wt_base,
        0,
    )) orelse return;
    if (run.wt_branch.len > 0 and info.base.len > 0 and info.ahead_text.len > 0) {
        try w.print(
            "\n- Branch {s}: {s} commits ahead of {s}",
            .{ run.wt_branch, info.ahead_text, info.base },
        );
        if (info.head_line.len > 0) {
            try w.writeAll("; head ");
            try clip_write(w, info.head_line);
        }
        try w.writeByte('.');
    }
    const dirty = info.facts.dirty orelse return;
    if (dirty == 0) {
        try w.print("\n- Worktree {s}: clean.", .{run.wt_path});
    } else try w.print("\n- Worktree {s}: {d} files not committed.", .{ run.wt_path, dirty });
}

/// One line of at most `LINE_BYTES_MAX` bytes, cut at the start of a character.
fn clip_write(w: *Writer, line: []const u8) Writer.Error!void {
    var cut = std.mem.trim(u8, line, " \t\r\n");
    if (std.mem.findScalar(u8, cut, '\n')) |at| cut = cut[0..at];
    if (cut.len <= LINE_BYTES_MAX) return w.writeAll(cut);
    var end: usize = LINE_BYTES_MAX;
    while (end > 0 and cut[end] & 0xC0 == 0x80) end -= 1;
    try w.writeAll(cut[0..end]);
    try w.writeAll("…");
}

fn last_line(text_in: []const u8) []const u8 {
    const at = std.mem.findScalarLast(u8, text_in, '\n') orelse return text_in;
    return text_in[at + 1 ..];
}

/// The tools whose calls can run checks.
const CheckTool = enum { codemode, bash, check };
const CHECK_TOOLS = std.StaticStringMap(CheckTool).initComptime(.{
    .{ "codemode", .codemode },
    .{ "bash", .bash },
    .{ "check", .check },
});
const SCRIPT_KEYS = [_][]const u8{
    "tests{", "check{", "headless{", "test.sh", "build.sh", "headless_check", "xcheck",
};
const COMMAND_KEYS = [_][]const u8{
    "test.sh", "build.sh", "headless_check", "xcheck", "zig build", "hostlink_probe",
};

/// Whether a call with `name` and the JSON `args` runs checks.
pub fn check_call(name: []const u8, args: []const u8) bool {
    const keys: []const []const u8 = switch (CHECK_TOOLS.get(name) orelse return false) {
        .codemode => &SCRIPT_KEYS,
        .bash => &COMMAND_KEYS,
        .check => return true,
    };
    for (keys) |key| if (std.mem.find(u8, args, key) != null) return true;
    return false;
}

/// Closed set of transcript message roles recognized by the resume note and handoff readers.
pub const MessageRole = enum {
    user,
    assistant,
    tool_result,
};

const MESSAGE_ROLES = std.StaticStringMap(MessageRole).initComptime(.{
    .{ "user", .user },
    .{ "custom", .user },
    .{ "assistant", .assistant },
    .{ "toolResult", .tool_result },
});

const ContentPartKind = enum { toolCall };

/// One bounded message summary extracted from the transcript.
pub const TranscriptMessage = struct {
    role: MessageRole,
    text: []const u8,
};

pub const Seen = struct {
    /// The name of the last tool call.
    tool: []const u8 = "",
    /// The last check call and the first line of its result: "codemode: ok"; empty: none.
    check: []const u8 = "",
    /// Bounded tail of messages (chronological order) when requested by `transcript_read_messages`.
    messages: []const TranscriptMessage = &.{},
    /// Count of older messages omitted from `messages`.
    messages_more: u32 = 0,
};

const Rows = struct {
    arena: Allocator,
    /// The newest first.
    list: [ROWS_MAX][]const u8 = undefined,
    len: u32 = 0,
    out_of_memory: bool = false,

    fn row(context: *anyopaque, _: i64, data: []const u8) bool {
        const rows: *Rows = @ptrCast(@alignCast(context));
        assert(rows.len < ROWS_MAX);
        rows.list[rows.len] = rows.arena.dupe(u8, data) catch {
            rows.out_of_memory = true;
            return false;
        };
        rows.len += 1;
        return rows.len < ROWS_MAX;
    }
};

/// The last tool call and the last check call in the newest rows of `log`.
pub fn transcript_read(arena: Allocator, log: transcript.Log) error{OutOfMemory}!Seen {
    return transcript_read_messages(arena, log, 0);
}

/// Like `transcript_read`, and when `messages_max > 0` also collects the last `messages_max`
/// messages in chronological order with `messages_more` counting omitted older ones.
pub fn transcript_read_messages(
    arena: Allocator,
    log: transcript.Log,
    messages_max: u32,
) error{OutOfMemory}!Seen {
    var rows: Rows = .{ .arena = arena };
    if (log.newest_fn) |newest| {
        newest(log.context, .{ .context = &rows, .row_fn = Rows.row }) catch |err| switch (err) {
            error.LogFailed => return .{},
        };
    }
    if (rows.out_of_memory) return error.OutOfMemory;
    var seen: Seen = .{};
    var call_id: []const u8 = "";
    var call_name: []const u8 = "";
    var result: []const u8 = "";
    var collected: std.ArrayList(TranscriptMessage) = .empty;
    var index = rows.len;
    while (index > 0) {
        index -= 1;
        const row = rows.list[index];
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, row, .{}) catch
            continue;
        if (parsed != .object) continue;
        const message = parsed.object;
        const role = MESSAGE_ROLES.get(string_of(message.get("role"))) orelse continue;
        const content = message.get("content") orelse continue;
        if (messages_max > 0) {
            if (try message_summary(arena, role, message, content)) |summary| {
                try collected.append(arena, .{ .role = role, .text = summary });
            }
        }
        if (content != .array) continue;
        switch (role) {
            .user => {},
            .assistant => {
                for (content.array.items) |part| {
                    if (part != .object) continue;
                    const kind = std.meta.stringToEnum(
                        ContentPartKind,
                        string_of(part.object.get("type")),
                    ) orelse continue;
                    if (kind != .toolCall) continue;
                    const name = string_of(part.object.get("name"));
                    seen.tool = name;
                    const args = try std.json.Stringify.valueAlloc(
                        arena,
                        part.object.get("arguments") orelse .null,
                        .{},
                    );
                    if (!check_call(name, args)) continue;
                    call_id = string_of(part.object.get("id"));
                    call_name = name;
                    result = "";
                }
            },
            .tool_result => {
                const id = string_of(message.get("toolCallId"));
                if (call_id.len == 0 or !std.mem.eql(u8, id, call_id)) continue;
                const first = first_content_text(content.array.items);
                const failed = if (message.get("isError")) |v| v == .bool and v.bool else false;
                var out: std.Io.Writer.Allocating = .init(arena);
                if (failed) out.writer.writeAll("error: ") catch return error.OutOfMemory;
                clip_write(&out.writer, first) catch return error.OutOfMemory;
                result = out.written();
            },
        }
    }
    if (messages_max > 0 and collected.items.len > 0) {
        const limit: usize = @intCast(messages_max);
        if (collected.items.len > limit) {
            const cut = collected.items.len - limit;
            seen.messages = collected.items[cut..];
            seen.messages_more = @intCast(@min(cut, std.math.maxInt(u32)));
        } else {
            seen.messages = collected.items;
        }
    }
    if (call_id.len == 0) return seen;
    seen.check = if (result.len == 0)
        try arena.print("{s} (no result: it was interrupted).", .{call_name})
    else
        try arena.print("{s}: {s}", .{ call_name, result });
    return seen;
}

fn first_content_text(items: []const std.json.Value) []const u8 {
    for (items) |part| {
        if (part != .object) continue;
        const part_text = string_of(part.object.get("text"));
        if (std.mem.trim(u8, part_text, " \t\r\n").len == 0) continue;
        return part_text;
    }
    return "";
}

fn message_summary(
    arena: Allocator,
    role: MessageRole,
    message: std.json.ObjectMap,
    content: std.json.Value,
) error{OutOfMemory}!?[]const u8 {
    if (content == .string) {
        const trimmed = std.mem.trim(u8, content.string, " \t\r\n");
        if (trimmed.len == 0) return null;
        return trimmed;
    }
    if (content != .array) return null;
    const text_part = first_content_text(content.array.items);
    switch (role) {
        .user => return if (text_part.len > 0) text_part else null,
        .assistant => {
            if (text_part.len > 0) return text_part;
            for (content.array.items) |part| {
                if (part != .object) continue;
                const kind = std.meta.stringToEnum(
                    ContentPartKind,
                    string_of(part.object.get("type")),
                ) orelse continue;
                if (kind != .toolCall) continue;
                const name = string_of(part.object.get("name"));
                if (name.len > 0) return try arena.print("[toolCall: {s}]", .{name});
            }
            return null;
        },
        .tool_result => {
            if (text_part.len == 0) return null;
            const failed = if (message.get("isError")) |v| v == .bool and v.bool else false;
            if (!failed) return text_part;
            return try arena.print("error: {s}", .{text_part});
        },
    }
}

fn string_of(value: ?std.json.Value) []const u8 {
    const v = value orelse return "";
    return if (v == .string) v.string else "";
}

const testing = std.testing;

const MemoryLog = struct {
    rows: []const []const u8,

    fn log(m: *MemoryLog) transcript.Log {
        return .{ .context = m, .newest_fn = newest };
    }

    fn newest(context: ?*anyopaque, visit: transcript.Visit) error{LogFailed}!void {
        const m: *MemoryLog = @ptrCast(@alignCast(context.?));
        var index = m.rows.len;
        while (index > 0) {
            index -= 1;
            if (!visit.row(@intCast(index + 1), m.rows[index])) return;
        }
    }
};

test "resume note: the end, plan step, commits ahead, uncommitted files, last tool and check" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tree = try git_facts.test_repo(arena, io, &tmp);
    const note = try head(testing.allocator, .failed, .overload, "\n529 Overloaded\nmore");
    defer testing.allocator.free(note);
    const run: Run = .{
        .plan = 7,
        .step = 2,
        .worktree = true,
        .wt_path = tree,
        .wt_branch = "ymir/w",
        .wt_base = "main",
        .note = note,
    };
    var log: MemoryLog = .{ .rows = &.{
        \\{"role":"assistant","content":[{"type":"toolCall","id":"c1","name":"bash",
        \\"arguments":{"command":"./test.sh src/x"}}]}
        ,
        \\{"role":"toolResult","content":[{"type":"text","text":"FAIL 1 of 3 tests\nmore"}],
        \\"toolCallId":"c1","isError":true}
        ,
        \\{"role":"assistant","content":[{"type":"toolCall","id":"c2","name":"read",
        \\"arguments":{"path":"a"}}]}
        ,
    } };
    const head_line = std.mem.trimEnd(u8, (try risk_review.git(arena, io, tree, &.{
        "log", "-1", "--format=%h %s",
    })).?, "\n");
    const want = try arena.print(
        "[resume note] Your last run ended: failed (overload): 529 Overloaded.\n" ++
            "- Plan 7 step 2.\n- Branch ymir/w: 2 commits ahead of main; head {s}.\n" ++
            "- Worktree {s}: 1 files not committed.\n- Last tool call: read.\n" ++
            "- Last check: bash: error: FAIL 1 of 3 tests\n" ++
            "Check these claims on the worktree before you go on; do not redo finished work.",
        .{ head_line, tree },
    );
    try testing.expectEqualStrings(want, try text(arena, io, &run, log.log(), ""));
}

test "resume note: a death with no tree yet; a check call with no result; a done end" {
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const note = try head(arena, .died, .crash, "the agent exited (code 0) before finishing");
    const run: Run = .{
        .worktree = true,
        .note = note,
        .note_tool = "bash",
        .note_tail = "  first\nlast line  \n",
    };
    var log: MemoryLog = .{ .rows = &.{
        \\{"role":"assistant","content":[{"type":"toolCall","id":"c1","name":"codemode",
        \\"arguments":{"code":"tests{}"}}]}
        ,
    } };
    try testing.expectEqualStrings(
        "[resume note] Your last run ended: died (crash): the agent exited (code 0) before " ++
            "finishing.\n- No worktree yet.\n- Last tool call: bash; its output ended: " ++
            "last line.\n- Last check: codemode (no result: it was interrupted).\n" ++
            "Check these claims on the worktree before you go on; do not redo finished work.",
        try text(arena, io, &run, log.log(), ""),
    );
    try testing.expectEqualStrings(
        "[resume note] Your last run ended: done.",
        try head(arena, .done, .done, "ignored"),
    );
    try testing.expectEqualStrings(
        "[resume note] Your last run ended: cancelled: by sup:s1.",
        try head(arena, .cancelled, .cancelled, "by sup:s1"),
    );
    try testing.expect(check_call("codemode", "{\"code\":\"tests{packages={\\\"x\\\"}}\"}"));
    try testing.expect(!check_call("bash", "{\"command\":\"ls\"}"));
    try testing.expect(check_call("check", "{}"));
}
