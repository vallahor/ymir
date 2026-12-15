//! The notes that join a tool result after its batch, in this order: the argument notes of the
//! call, the chain hint, the navigation hint, the lesson hint, the project hint and, for bash,
//! the sleep hint; the last result of the batch then gets the status lines, the focus note and
//! the guide line. Each note is one or more lines after a line feed. They go after the result
//! (after its masked count line) and never into the system prompt or the tools, so the cached
//! bytes stay the same.
//!
//! The agent makes the argument notes, the chain hint and the sleep hint; the notes that need the
//! project, the lessons or the subagents come from a `Sources` the runner gives.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const StepState = @import("../subagent/planner.zig").StepState;
pub const PlanWork = @import("../subagent/planner.zig").Work;
const sqlite = @import("../store/sqlite.zig");

/// A receiver longer than this is not compared: no chain pattern.
pub const KEY_MAX: usize = 512;
/// The head of a grep result that a next read may take its path from.
pub const SEEN_MAX: usize = 8192;
/// A bash sleep this long or longer while subagents run gets the sleep hint.
pub const SLEEP_POLL_MIN_S: f64 = 5;

/// One call of the batch as the note sources see it: its masked result.
pub const Call = struct {
    name: []const u8,
    args_json: []const u8,
    text: []const u8,
    is_error: bool,
    /// A script's failure that `is_error` leaves out (codemode).
    unflagged: Unflagged = .none,
    /// The calls a script made (codemode).
    nested: []const Nested = &.{},

    /// The call did not do all it was sent to do: its result is an error, or holds one.
    pub fn incomplete(call: Call) bool {
        return call.is_error or call.unflagged != .none;
    }
};

pub const Nested = @import("../codemode/catalog.zig").Nested;
pub const Unflagged = @import("../codemode/catalog.zig").Unflagged;

/// The project's planner.db, backlog key, and optional owning session for keeper triage.
pub const KeeperBacklog = struct {
    db: sqlite.Db,
    project: []const u8,
    session: []const u8 = "",
};

/// The notes that need data outside the agent. Each gives "" when it has none.
pub const Sources = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The navigation line of a read or bash result.
        nav: *const fn (
            context: *anyopaque,
            arena: Allocator,
            call: Call,
        ) Allocator.Error![]const u8,
        /// The lesson line of a failure that a lesson matches.
        lesson: *const fn (
            context: *anyopaque,
            arena: Allocator,
            call: Call,
        ) Allocator.Error![]const u8,
        /// The project's own hints (`.ymir/notes.json`).
        project: *const fn (
            context: *anyopaque,
            arena: Allocator,
            call: Call,
        ) Allocator.Error![]const u8,
        /// The subagents of this agent that are queued, run or sleep.
        live_children: *const fn (context: *anyopaque) u32,
        /// The status lines of the subagents that changed since the last push.
        status: *const fn (context: *anyopaque, arena: Allocator) Allocator.Error![]const u8,
        /// The focus note of the batch.
        focus: *const fn (
            context: *anyopaque,
            arena: Allocator,
            calls: []const Call,
        ) Allocator.Error![]const u8,
        /// The orchestrator steers that arrived before this request boundary.
        take_steers: TakeSteers = none_steers,
        /// The agent's mail that arrived before this request boundary, as notice texts.
        take_mail: TakeSteers = none_steers,
        /// The live task anchor, borrowed until the next focus update.
        fold_anchor: *const fn (context: *anyopaque) []const u8 = none_anchor,
        /// The host-written open user requests ledger block for the fold summary.
        fold_ledger: *const fn (context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 =
            none_status,
        /// The host-written active plan block from planner.db for the fold summary.
        fold_plan: *const fn (context: *anyopaque, arena: Allocator) Allocator.Error![]const u8 =
            none_status,
        /// The host-written live workspace runtime state block for the fold summary.
        fold_runtime_state: *const fn (
            context: *anyopaque,
            arena: Allocator,
        ) Allocator.Error![]const u8 = none_status,
        /// The planner.db and project key for keeper triage; null when none is wired.
        keeper_backlog: *const fn (context: *anyopaque) ?KeeperBacklog = none_keeper_backlog,
        /// A fold took the old tool results out of the context.
        folded: *const fn (context: *anyopaque) void = none_folded,
        /// The open plan of the agent's session and its open steps that edit.
        plan_work: *const fn (context: *anyopaque) PlanWork = none_plan_work,
        /// Waits up to `ms` and ends early when mail comes for this agent or one of its
        /// subagents ends, or at `stop`.
        sleep_wait: *const fn (
            context: *anyopaque,
            ms: u32,
            stop: *const std.atomic.Value(bool),
        ) SleepEnd = none_sleep,

        const TakeSteers = *const fn (*anyopaque, Allocator) Allocator.Error![]const []const u8;
    };

    pub const none: Sources = .{
        .context = @ptrCast(@constCast(&NONE_STATE)),
        .vtable = &none_vtable,
    };
};

const NONE_STATE: u8 = 0;
const none_vtable: Sources.VTable = .{
    .nav = none_call,
    .lesson = none_call,
    .project = none_call,
    .live_children = none_count,
    .status = none_status,
    .focus = none_focus,
};

fn none_call(_: *anyopaque, _: Allocator, _: Call) Allocator.Error![]const u8 {
    return "";
}

fn none_count(_: *anyopaque) u32 {
    return 0;
}

fn none_status(_: *anyopaque, _: Allocator) Allocator.Error![]const u8 {
    return "";
}

fn none_focus(_: *anyopaque, _: Allocator, _: []const Call) Allocator.Error![]const u8 {
    return "";
}

fn none_steers(_: *anyopaque, _: Allocator) Allocator.Error![]const []const u8 {
    return &.{};
}

fn none_anchor(_: *anyopaque) []const u8 {
    return "";
}

fn none_keeper_backlog(_: *anyopaque) ?KeeperBacklog {
    return null;
}

fn none_folded(_: *anyopaque) void {}

fn none_plan_work(_: *anyopaque) PlanWork {
    return .none;
}

fn none_sleep(_: *anyopaque, _: u32, _: *const std.atomic.Value(bool)) SleepEnd {
    return .{ .why = .unavailable };
}

/// The non-empty parts joined by line feeds; "" when all are empty.
pub fn join(arena: Allocator, parts: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts) |part| {
        if (part.len == 0) continue;
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, part);
    }
    return out.items;
}

// The chain hint.

/// A pair of direct calls in two requests in a row that one codemode script does in one.
pub const Pattern = enum {
    edit_check,
    check_test,
    send_wait,
    claim_edit,
    grep_read,
    read_chain,
};

pub const PATTERN_TEXT = std.EnumArray(Pattern, []const u8).init(.{
    .edit_check = "hint: next time in one codemode script: edit{...}; " ++
        "local ok,o=check{paths={p}}",
    .check_test = "hint: next time in one codemode script: local ok,o=check{paths={p}}; text(ok " ++
        "and run{cmd=\"<test>\"} or o)",
    .send_wait = "hint: only when blocked or asked to wait: send then subagent.wait in one " ++
        "codemode script; main delegates and stays available",
    .claim_edit = "hint: next time in one codemode script: claim{paths={p}}; " ++
        "edit{path=p,...}; check{paths={p}}",
    .grep_read = "hint: next time in one codemode script: text(grep{path=p,pattern=...,context=3}) " ++
        "reads each grep hit with context",
    .read_chain = "hint: one read-only call per request costs a round trip each; batch the next " ++
        "reads in one codemode script",
});

/// The direct tools a chain pattern names.
const Direct = enum {
    edit,
    write,
    check,
    grep,
    read,
    bash,
    find,
    ls,
    msg,
    wait,
    subagent,
    claim,
    plan,
};
const ChainAction = enum { wait, send, claim, step, other };
const CHAIN_ACTIONS = std.StaticStringMap(ChainAction).initComptime(.{
    .{ "wait", .wait },
    .{ "send", .send },
    .{ "claim", .claim },
    .{ "step", .step },
});

/// The previous request's one direct call: its tool and its receiver, in fixed buffers.
pub const Chain = struct {
    shown: std.EnumSet(Pattern) = .empty,
    prev: ?Direct = null,
    /// The receiver: the path, the message's receiver, the claimed paths or "done" for a step.
    key: [KEY_MAX]u8 = undefined,
    key_len: u32 = 0,
    /// The head of a grep result: the paths a read may take from it.
    seen: [SEEN_MAX]u8 = undefined,
    seen_len: u32 = 0,

    /// The hint for a request that made only `call` (once per pattern); `calls`: the
    /// request's number of calls. Then `call` is the previous call. "" when none.
    pub fn next(
        chain: *Chain,
        arena: Allocator,
        call: Call,
        calls: usize,
    ) Allocator.Error![]const u8 {
        const name = std.meta.stringToEnum(Direct, call.name);
        if (calls != 1 or call.is_error or name == null) {
            chain.clear();
            return "";
        }
        const args: ?std.json.Value = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena,
            call.args_json,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        const action: ChainAction = switch (name.?) {
            .subagent, .msg, .claim, .plan => CHAIN_ACTIONS.get(
                string_of(args, "action"),
            ) orelse .other,
            else => .other,
        };
        const pattern = try chain.match(arena, name.?, args, action);
        chain.clear();
        try chain.remember(arena, name.?, args, action, call.text);
        const found = pattern orelse return "";
        if (chain.shown.contains(found)) return "";
        chain.shown.insert(found);
        return PATTERN_TEXT.get(found);
    }

    fn clear(chain: *Chain) void {
        chain.prev = null;
        chain.key_len = 0;
        chain.seen_len = 0;
    }

    fn match(
        chain: *const Chain,
        arena: Allocator,
        name: Direct,
        args: ?std.json.Value,
        action: ChainAction,
    ) Allocator.Error!?Pattern {
        const prev = chain.prev orelse return null;
        const key = chain.key[0..chain.key_len];
        if ((prev == .edit or prev == .write) and name == .check) {
            const paths = try strings_of(arena, args, "paths");
            if (paths.len == 0) return .edit_check;
            for (paths) |path| if (same_path(path, key)) return .edit_check;
            return null;
        }
        if (prev == .check and name == .bash) {
            if (std.mem.find(u8, string_of(args, "command"), "test") != null) return .check_test;
            return null;
        }
        const waits = name == .wait or (name == .subagent and action == .wait);
        if (prev == .msg and waits) {
            const to = string_of(args, if (name == .wait) "arg" else "id");
            if (to.len == 0 or std.mem.eql(u8, to, key)) return .send_wait;
            return null;
        }
        if (prev == .claim and (name == .edit or name == .write)) {
            const path = string_of(args, "path");
            var claimed = std.mem.splitScalar(u8, key, '\n');
            while (claimed.next()) |item|
                if (path.len > 0 and same_path(path, item)) return .claim_edit;
            return null;
        }
        if (prev == .grep and name == .read) {
            const path = string_of(args, "path");
            if (path.len > 0 and std.mem.find(u8, chain.seen[0..chain.seen_len], path) != null)
                return .grep_read;
            return null;
        }
        if (read_only(prev) and read_only(name)) return .read_chain;
        return null;
    }

    fn remember(
        chain: *Chain,
        arena: Allocator,
        name: Direct,
        args: ?std.json.Value,
        action: ChainAction,
        text: []const u8,
    ) Allocator.Error!void {
        switch (name) {
            .edit, .write, .check, .grep, .read, .bash, .find, .ls => {
                chain.prev = name;
                chain.set_key(string_of(args, "path"));
            },
            .msg => switch (action) {
                .send => {
                    chain.prev = .msg;
                    chain.set_key(string_of(args, "to"));
                },
                else => {},
            },
            .claim => switch (action) {
                .claim => {
                    chain.prev = .claim;
                    const paths = try strings_of(arena, args, "paths");
                    chain.set_key(try std.mem.join(arena, "\n", paths));
                },
                else => {},
            },
            .plan => switch (action) {
                .step => {
                    const state = std.meta.stringToEnum(StepState, string_of(args, "state"));
                    if (state == .done) chain.prev = .plan;
                },
                else => {},
            },
            .wait, .subagent => {},
        }
        if (name != .grep) assert(chain.seen_len == 0);
        if (name == .grep) {
            const n = @min(text.len, SEEN_MAX);
            @memcpy(chain.seen[0..n], text[0..n]);
            chain.seen_len = @intCast(n);
        }
    }

    /// A receiver too long to compare keeps none: no pattern.
    fn set_key(chain: *Chain, text: []const u8) void {
        if (text.len > KEY_MAX) return;
        assert(chain.key_len == 0);
        @memcpy(chain.key[0..text.len], text);
        chain.key_len = @intCast(text.len);
    }
};

/// A direct call that only reads: two in a row in two requests are a batch the model missed.
fn read_only(name: Direct) bool {
    return switch (name) {
        .read, .grep, .find, .ls => true,
        else => false,
    };
}

fn string_of(args: ?std.json.Value, field: []const u8) []const u8 {
    const value = args orelse return "";
    if (value != .object) return "";
    const got = value.object.get(field) orelse return "";
    return if (got == .string) got.string else "";
}

fn strings_of(
    arena: Allocator,
    args: ?std.json.Value,
    field: []const u8,
) Allocator.Error![]const []const u8 {
    const value = args orelse return &.{};
    if (value != .object) return &.{};
    const got = value.object.get(field) orelse return &.{};
    if (got != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (got.array.items) |item| if (item == .string) try out.append(arena, item.string);
    return out.items;
}

/// The same file, one path relative and one absolute, or a folder claim ("src/") that holds it.
fn same_path(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    if (std.mem.eql(u8, a, b)) return true;
    if (std.mem.endsWith(u8, b, "/")) {
        if (std.mem.startsWith(u8, a, b)) return true;
        if (slash_in(a, b)) return true;
    }
    return slash_end(a, b) or slash_end(b, a);
}

/// `text` holds "/" followed by `part`.
fn slash_in(text: []const u8, part: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, part)) |found| : (at = found + 1) {
        if (found > 0 and text[found - 1] == '/') return true;
    }
    return false;
}

/// `text` ends with "/" followed by `part`.
fn slash_end(text: []const u8, part: []const u8) bool {
    return text.len > part.len and std.mem.endsWith(
        u8,
        text,
        part,
    ) and text[text.len - part.len - 1] == '/';
}

// The sleep hint.

/// A bash command that sleeps SLEEP_POLL_MIN_S or longer, alone or between other commands.
pub fn is_sleep_poll(command: []const u8) bool {
    var start: usize = 0;
    var i: usize = 0;
    while (i <= command.len) {
        const end = i == command.len;
        const two = !end and i + 1 < command.len and command[i] == '&' and command[i + 1] == '&';
        if (end or two or std.mem.findScalar(u8, ";|\n", command[i]) != null) {
            if (sleeps(command[start..i])) return true;
            i += if (two) 2 else 1;
            start = i;
            continue;
        }
        i += 1;
    }
    return false;
}

fn sleeps(segment: []const u8) bool {
    var fields = std.mem.tokenizeAny(u8, segment, " \t\r\n\x0b\x0c");
    const first = fields.next() orelse return false;
    const second = fields.next() orelse return false;
    if (!std.mem.eql(u8, first, "sleep")) return false;
    const seconds = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, second, "s")) catch return false;
    return seconds >= SLEEP_POLL_MIN_S;
}

/// The `command` of a bash call's arguments; "" when they hold none.
pub fn command_of(arena: Allocator, args_json: []const u8) Allocator.Error![]const u8 {
    const args: ?std.json.Value = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    return string_of(args, "command");
}

/// The hint a bash sleep gets while `live` subagents of this agent run; "" when none run.
pub fn sleep_hint(arena: Allocator, command: []const u8, live: u32) Allocator.Error![]const u8 {
    if (live == 0 or !is_sleep_poll(command)) return "";
    return arena.print("hint: {d} of your subagents run. Their ends and messages come as " ++
        "mail and their changes as [ymir status] lines in tool results: do other work, or end " ++
        "your " ++
        "turn, instead of sleep polls.", .{live});
}

/// The pointer of a refused or ended shell sleep: the codemode waits that end at once.
pub const SLEEP_POINTER = "use the codemode helpers subagent.wait{ids={...}, seconds=N} or " ++
    "wait{mail=true, seconds=N} instead of a shell sleep: " ++
    "they end when a subagent ends or mail comes.";
/// The refusal of a command that only sleeps SLEEP_POLL_MIN_S or longer.
pub const SLEEP_REFUSAL = "sleep refused: " ++ SLEEP_POINTER;
/// The longest sleep that the note sources wait for; a longer one waits this long.
pub const SLEEP_WAIT_MS_MAX: u32 = 3_600_000;

/// The seconds of a command that only sleeps (each `;`, `&&` or line part is `sleep N`), when
/// they reach SLEEP_POLL_MIN_S; else null.
pub fn sleep_only_seconds(command: []const u8) ?f64 {
    var total: f64 = 0;
    var parts: u32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= command.len) {
        const end = i == command.len;
        const two = !end and i + 1 < command.len and command[i] == '&' and command[i + 1] == '&';
        if (end or two or command[i] == ';' or command[i] == '\n') {
            const segment = command[start..i];
            if (std.mem.trim(u8, segment, " \t\r\x0b\x0c").len > 0) {
                total += sleep_seconds(segment) orelse return null;
                parts += 1;
            }
            i += if (two) 2 else 1;
            start = i;
            continue;
        }
        i += 1;
    }
    if (parts == 0 or !(total >= SLEEP_POLL_MIN_S)) return null;
    return total;
}

/// The seconds of a part that is exactly `sleep N`; else null.
fn sleep_seconds(segment: []const u8) ?f64 {
    var fields = std.mem.tokenizeAny(u8, segment, " \t\r\n\x0b\x0c");
    const first = fields.next() orelse return null;
    const second = fields.next() orelse return null;
    if (fields.next() != null) return null;
    if (!std.mem.eql(u8, first, "sleep")) return null;
    const seconds = std.fmt.parseFloat(f64, std.mem.trimEnd(u8, second, "s")) catch return null;
    if (!(seconds >= 0)) return null;
    return seconds;
}

/// How a sleep that the note sources waited for ended, and after how long.
pub const SleepEnd = struct {
    why: Why,
    waited_ms: i64 = 0,

    pub const Why = enum {
        /// No subagents' rows here: the caller runs the sleep itself.
        unavailable,
        elapsed,
        mail,
        subagent_ended,
        stopped,
    };
};

/// The result text of a sleep that ended as `end` says.
pub fn sleep_text(arena: Allocator, end: SleepEnd) Allocator.Error![]const u8 {
    assert(end.why != .unavailable);
    const seconds = @divFloor(@max(end.waited_ms, 0), std.time.ms_per_s);
    return switch (end.why) {
        .unavailable => unreachable,
        .elapsed => arena.print("sleep: {d} s passed; no mail came and no subagent ended.", .{
            seconds,
        }),
        .mail => arena.print("sleep: ended after {d} s: mail came. Next time {s}", .{
            seconds,
            SLEEP_POINTER,
        }),
        .subagent_ended => arena.print(
            "sleep: ended after {d} s: a subagent ended. Next time {s}",
            .{
                seconds,
                SLEEP_POINTER,
            },
        ),
        .stopped => "sleep: stopped",
    };
}

// Tests.

const testing = std.testing;

const ReferenceHintCall = struct {
    name: []const u8,
    args: []const u8,
    text: []const u8 = "ok",
    count: u32 = 1,
    want: ?[]const u8 = null,
};

// reference: src/agent_core/hint_test.odin:13
test "codemode reference: each direct call pattern hints once" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const hint_text = std.EnumArray(Pattern, []const u8).init(.{
        .edit_check = "hint: next time in one codemode script: edit{...}; " ++
            "local ok,o=check{paths={p}}",
        .check_test = "hint: next time in one codemode script: local ok,o=check{paths={p}}; " ++
            "text(ok and run{cmd=\"<test>\"} or o)",
        .send_wait = "hint: only when blocked or asked to wait: send then subagent.wait in one " ++
            "codemode script; main delegates and stays available",
        .claim_edit = "hint: next time in one codemode script: claim{paths={p}}; " ++
            "edit{path=p,...}; check{paths={p}}",
        .grep_read = "hint: next time in one codemode script: text(grep{path=p,pattern=...,context=3}) " ++
            "reads each grep hit with context",
        .read_chain = "hint: one read-only call per request costs a round trip each; batch the " ++
            "next reads in one codemode script",
    });
    const fixture_1 = [_]ReferenceHintCall{
        .{
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\",\"old\":\"a\",\"new\":\"b\"}",
            .want = "",
        },
        .{
            .name = "check",
            .args = "{\"paths\":[\"/w/src/a.odin\"]}",
            .want = hint_text.get(.edit_check),
        },
        .{
            .name = "bash",
            .args = "{\"command\":\"./test.sh agent_core\"}",
            .want = hint_text.get(.check_test),
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\"}",
        },
        .{
            .name = "check",
            .args = "{\"paths\":[\"src/a.odin\"]}",
            .want = "",
        },
    };
    const fixture_2 = [_]ReferenceHintCall{
        .{
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\"}",
        },
        .{
            .name = "check",
            .args = "{\"paths\":[\"src/b.odin\"]}",
            .want = "",
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\"}",
        },
        .{
            .name = "codemode",
            .args = "{\"code\":\"text(1)\"}",
        },
        .{
            .name = "check",
            .args = "{\"paths\":[\"src/a.odin\"]}",
            .want = "",
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\"}",
            .count = 2,
        },
        .{
            .name = "check",
            .args = "{\"paths\":[\"src/a.odin\"]}",
            .want = "",
        },
        .{
            .name = "msg",
            .args = "{\"action\":\"send\",\"to\":\"yw_1\",\"text\":\"x\"}",
        },
        .{
            .name = "subagent",
            .args = "{\"action\":\"wait\",\"id\":\"yw_1\"}",
            .want = hint_text.get(.send_wait),
        },
        .{
            .name = "claim",
            .args = "{\"action\":\"claim\",\"paths\":[\"src/\"]}",
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"src/x.odin\"}",
            .want = hint_text.get(.claim_edit),
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"x\"}",
            .text = "src/x.odin:3:x",
        },
        .{
            .name = "read",
            .args = "{\"path\":\"src/y.odin\"}",
            .want = "",
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"x\"}",
            .text = "src/x.odin:3:x",
        },
        .{
            .name = "read",
            .args = "{\"path\":\"src/x.odin\"}",
            .want = hint_text.get(.grep_read),
        },
        .{
            .name = "plan",
            .args = "{\"action\":\"step\",\"step\":1,\"state\":\"done\"}",
        },
        .{
            .name = "read",
            .args = "{\"path\":\"src/z.odin\"}",
            .want = "",
        },
        .{
            .name = "plan",
            .args = "{\"action\":\"step\",\"step\":2,\"state\":\"done\"}",
        },
        .{
            .name = "read",
            .args = "{\"path\":\"src/z.odin\"}",
            .want = "",
        },
    };
    const fixture_3 = [_]ReferenceHintCall{
        .{
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\"}",
        },
        .{
            .name = "codemode",
            .args = "{\"code\":\"check{paths={'src/a.odin'}}\"}",
            .want = "",
        },
    };
    const fixture_4 = [_]ReferenceHintCall{
        .{
            .name = "ls",
            .args = "{\"path\":\"src\"}",
            .want = "",
        },
        .{
            .name = "read",
            .args = "{\"path\":\"src/a.odin\"}",
            .want = hint_text.get(.read_chain),
        },
    };
    const fixture_5 = [_]ReferenceHintCall{
        .{
            .name = "read",
            .args = "{\"path\":\"src/a.odin\"}",
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"src/a.odin\"}",
        },
        .{
            .name = "read",
            .args = "{\"path\":\"src/b.odin\"}",
            .want = "",
        },
    };
    const fixtures = [_][]const ReferenceHintCall{
        &fixture_1, &fixture_2, &fixture_3, &fixture_4, &fixture_5,
    };
    for (fixtures) |fixture| {
        var chain: Chain = .{};
        for (fixture) |item| {
            const got = try chain.next(memory.allocator(), .{
                .name = item.name,
                .args_json = item.args,
                .text = item.text,
                .is_error = false,
            }, item.count);
            if (item.want) |want| {
                try testing.expectEqualStrings(want, got);
                try testing.expect(got.len <= 130);
            }
        }
    }
    for (std.enums.values(Pattern)) |pattern| {
        const line = PATTERN_TEXT.get(pattern);
        try testing.expect(line.len <= 130);
        try testing.expect(std.mem.startsWith(u8, line, "hint: "));
    }
}

test "notes: a chain of two direct calls gets its hint once; a batch or an error clears the chain" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var chain: Chain = .{};
    const edit: Call = .{
        .name = "edit",
        .args_json = "{\"path\":\"/r/src/a.zig\"}",
        .text = "ok",
        .is_error = false,
    };
    const check: Call = .{
        .name = "check",
        .args_json = "{\"paths\":[\"src/a.zig\"]}",
        .text = "ok",
        .is_error = false,
    };
    try testing.expectEqualStrings("", try chain.next(arena, edit, 1));
    try testing.expectEqualStrings(PATTERN_TEXT.get(.edit_check), try chain.next(arena, check, 1));
    const bash: Call = .{
        .name = "bash",
        .args_json = "{\"command\":\"zig build test\"}",
        .text = "ok",
        .is_error = false,
    };
    try testing.expectEqualStrings(PATTERN_TEXT.get(.check_test), try chain.next(arena, bash, 1));
    // Once per pattern.
    _ = try chain.next(arena, edit, 1);
    try testing.expectEqualStrings("", try chain.next(arena, check, 1));
    // A batch of two clears the previous call.
    const read: Call = .{
        .name = "read",
        .args_json = "{\"path\":\"a.zig\"}",
        .text = "x",
        .is_error = false,
    };
    _ = try chain.next(arena, read, 2);
    try testing.expectEqualStrings("", try chain.next(arena, read, 1));
    try testing.expectEqualStrings(PATTERN_TEXT.get(.read_chain), try chain.next(arena, read, 1));
    // A grep, then a read of a path it found.
    const grep: Call = .{
        .name = "grep",
        .args_json = "{\"pattern\":\"x\"}",
        .text = "src/b.zig:3: x",
        .is_error = false,
    };
    try testing.expectEqualStrings("", try chain.next(arena, grep, 1));
    const read_b: Call = .{
        .name = "read",
        .args_json = "{\"path\":\"src/b.zig\"}",
        .text = "x",
        .is_error = false,
    };
    try testing.expectEqualStrings(PATTERN_TEXT.get(.grep_read), try chain.next(arena, read_b, 1));
    // A codemode call never chains.
    const codemode: Call = .{
        .name = "codemode",
        .args_json = "{}",
        .text = "x",
        .is_error = false,
    };
    try testing.expectEqualStrings("", try chain.next(arena, codemode, 1));
    try testing.expectEqual(null, chain.prev);
}

test "notes: a bash sleep of 5 s or more while subagents run gets the sleep hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(is_sleep_poll("sleep 5"));
    try testing.expect(is_sleep_poll("make && sleep 30s; ls"));
    try testing.expect(is_sleep_poll("ls | sleep 10"));
    try testing.expect(!is_sleep_poll("sleep 4.5"));
    try testing.expect(!is_sleep_poll("sleep"));
    try testing.expect(!is_sleep_poll("echo sleep 10"));
    try testing.expectEqualStrings("hint: 2 of your subagents run. Their ends and messages come " ++
        "as mail and their changes as [ymir status] lines in tool results: do other work, or " ++
        "end your turn, instead of sleep polls.", try sleep_hint(arena, "sleep 10", 2));
    try testing.expectEqualStrings("", try sleep_hint(arena, "sleep 10", 0));
    try testing.expectEqualStrings("", try sleep_hint(arena, "sleep 1", 2));
}

// no reference test: git grep -n -i -E 'sleep_poll|shell sleep|bare sleep' a0301b53d -- src
// (only the sleep hint, no refusal or early wake)
test "notes: mail wake: only a command that only sleeps 5 s or more is a sleep-only command" {
    try testing.expectEqual(30, sleep_only_seconds("sleep 30"));
    try testing.expectEqual(10, sleep_only_seconds("sleep 4; sleep 6s"));
    try testing.expectEqual(null, sleep_only_seconds("sleep 2"));
    try testing.expectEqual(null, sleep_only_seconds("sleep 30 && make"));
    try testing.expectEqual(null, sleep_only_seconds("sleep 30 | cat"));
    try testing.expectEqual(null, sleep_only_seconds("sleep 30 &"));
    try testing.expectEqual(null, sleep_only_seconds("sleep"));
    try testing.expectEqual(null, sleep_only_seconds(""));
}

test "notes: join skips empty parts" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "a\nb",
        try join(arena_state.allocator(), &.{ "", "a", "", "b", "" }),
    );
    try testing.expectEqualStrings("", try join(arena_state.allocator(), &.{ "", "" }));
}
fn reference_hint(
    chain: *Chain,
    arena: Allocator,
    name: []const u8,
    args: []const u8,
    text: []const u8,
    calls: usize,
) Allocator.Error![]const u8 {
    return chain.next(arena, .{
        .name = name,
        .args_json = args,
        .text = text,
        .is_error = false,
    }, calls);
}

// reference: src/agent_core/hint_test.odin:14
test "reference contract: pattern hints once per pattern" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const expected = std.EnumArray(Pattern, []const u8).init(.{
        .edit_check = "hint: next time in one codemode script: edit{...}; local " ++
            "ok,o=check{paths={p}}",
        .check_test = "hint: next time in one codemode script: local ok,o=check{paths={p}}; " ++
            "text(ok and run{cmd=\"<test>\"} or o)",
        .send_wait = "hint: only when blocked or asked to wait: send then subagent.wait in " ++
            "one codemode script; main delegates and stays available",
        .claim_edit = "hint: next time in one codemode script: claim{paths={p}}; " ++
            "edit{path=p,...}; check{paths={p}}",
        .grep_read = "hint: next time in one codemode script: " ++
            "text(grep{path=p,pattern=...,context=3}) reads each grep hit with context",
        .read_chain = "hint: one read-only call per request costs a round trip each; batch " ++
            "the next reads in one codemode script",
    });
    var chain: Chain = .{};
    var chain2: Chain = .{};
    var chain3: Chain = .{};
    var chain4: Chain = .{};
    var chain5: Chain = .{};
    try testing.expectEqualStrings(
        "",
        try reference_hint(
            &chain,
            arena,
            "edit",
            "{\"path\":\"src/a.odin\",\"old\":\"a\",\"new\":\"b\"}",
            "ok",
            1,
        ),
    );
    const first = try reference_hint(
        &chain,
        arena,
        "check",
        "{\"paths\":[\"/w/src/a.odin\"]}",
        "ok",
        1,
    );
    try testing.expectEqualStrings(expected.get(.edit_check), first);
    try testing.expect(first.len <= 130);
    try testing.expectEqualStrings(
        expected.get(.check_test),
        try reference_hint(
            &chain,
            arena,
            "bash",
            "{\"command\":\"./test.sh agent_core\"}",
            "ok",
            1,
        ),
    );
    _ = try reference_hint(&chain, arena, "edit", "{\"path\":\"src/a.odin\"}", "ok", 1);
    try testing.expectEqualStrings(
        "",
        try reference_hint(&chain, arena, "check", "{\"paths\":[\"src/a.odin\"]}", "ok", 1),
    );
    _ = try reference_hint(&chain2, arena, "edit", "{\"path\":\"src/a.odin\"}", "ok", 1);
    try testing.expectEqualStrings(
        "",
        try reference_hint(&chain2, arena, "check", "{\"paths\":[\"src/b.odin\"]}", "ok", 1),
    );
    _ = try reference_hint(&chain2, arena, "edit", "{\"path\":\"src/a.odin\"}", "ok", 1);
    _ = try reference_hint(&chain2, arena, "codemode", "{\"code\":\"text(1)\"}", "ok", 1);
    try testing.expectEqualStrings(
        "",
        try reference_hint(&chain2, arena, "check", "{\"paths\":[\"src/a.odin\"]}", "ok", 1),
    );
    _ = try reference_hint(&chain2, arena, "edit", "{\"path\":\"src/a.odin\"}", "ok", 2);
    try testing.expectEqualStrings(
        "",
        try reference_hint(&chain2, arena, "check", "{\"paths\":[\"src/a.odin\"]}", "ok", 1),
    );
    _ = try reference_hint(
        &chain2,
        arena,
        "msg",
        "{\"action\":\"send\",\"to\":\"yw_1\",\"text\":\"x\"}",
        "ok",
        1,
    );
    try testing.expectEqualStrings(
        expected.get(.send_wait),
        try reference_hint(
            &chain2,
            arena,
            "subagent",
            "{\"action\":\"wait\",\"id\":\"yw_1\"}",
            "ok",
            1,
        ),
    );
    _ = try reference_hint(
        &chain2,
        arena,
        "claim",
        "{\"action\":\"claim\",\"paths\":[\"src/\"]}",
        "ok",
        1,
    );
    try testing.expectEqualStrings(
        expected.get(.claim_edit),
        try reference_hint(&chain2, arena, "edit", "{\"path\":\"src/x.odin\"}", "ok", 1),
    );
    _ = try reference_hint(&chain2, arena, "grep", "{\"pattern\":\"x\"}", "src/x.odin:3:x", 1);
    try testing.expectEqualStrings(
        "",
        try reference_hint(&chain2, arena, "read", "{\"path\":\"src/y.odin\"}", "ok", 1),
    );
    _ = try reference_hint(&chain2, arena, "grep", "{\"pattern\":\"x\"}", "src/x.odin:3:x", 1);
    try testing.expectEqualStrings(
        expected.get(.grep_read),
        try reference_hint(&chain2, arena, "read", "{\"path\":\"src/x.odin\"}", "ok", 1),
    );
    _ = try reference_hint(
        &chain2,
        arena,
        "plan",
        "{\"action\":\"step\",\"step\":1,\"state\":\"done\"}",
        "ok",
        1,
    );
    try testing.expectEqualStrings(
        "",
        try reference_hint(&chain2, arena, "read", "{\"path\":\"src/z.odin\"}", "ok", 1),
    );
    _ = try reference_hint(
        &chain2,
        arena,
        "plan",
        "{\"action\":\"step\",\"step\":2,\"state\":\"done\"}",
        "ok",
        1,
    );
    try testing.expectEqualStrings(
        "",
        try reference_hint(&chain2, arena, "read", "{\"path\":\"src/z.odin\"}", "ok", 1),
    );
    _ = try reference_hint(&chain3, arena, "edit", "{\"path\":\"src/a.odin\"}", "ok", 1);
    try testing.expectEqualStrings(
        "",
        try reference_hint(
            &chain3,
            arena,
            "codemode",
            "{\"code\":\"check{paths={'src/a.odin'}}\"}",
            "ok",
            1,
        ),
    );
    try testing.expectEqualStrings(
        "",
        try reference_hint(&chain4, arena, "ls", "{\"path\":\"src\"}", "ok", 1),
    );
    try testing.expectEqualStrings(
        expected.get(.read_chain),
        try reference_hint(&chain4, arena, "read", "{\"path\":\"src/a.odin\"}", "ok", 1),
    );
    _ = try reference_hint(&chain5, arena, "read", "{\"path\":\"src/a.odin\"}", "ok", 1);
    _ = try reference_hint(&chain5, arena, "edit", "{\"path\":\"src/a.odin\"}", "ok", 1);
    try testing.expectEqualStrings(
        "",
        try reference_hint(&chain5, arena, "read", "{\"path\":\"src/b.odin\"}", "ok", 1),
    );
    for (std.enums.values(Pattern)) |pattern| {
        const got = PATTERN_TEXT.get(pattern);
        try testing.expect(got.len <= 130);
        try testing.expect(std.mem.startsWith(u8, got, "hint: "));
    }
}
