//! The notes that join a tool result after its batch, in this order: the argument notes of the
//! call, the chain hint, the navigation hint, the lesson hint, the project hint and, for bash,
//! the sleep hint; the last result of the batch then gets the status lines, the focus note and
//! the guide line. Each note is one or more lines after a line feed. They go after the result
//! (after its masked count line) and never into the system prompt or the tools, so the cached
//! bytes stay the same.
//!
//! The agent makes the argument notes, the chain hint and the sleep hint; the notes that need the
//! project, the lessons or the workers come from a `Sources` the runner gives.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const StepState = @import("../workers/planner.zig").StepState;

/// The deepest nesting of call arguments that `check_args` reads again.
pub const ARGS_DEPTH_MAX: u32 = 64;
/// A receiver longer than this is not compared: no chain pattern.
pub const KEY_MAX: usize = 512;
/// The head of a grep result that a next read may take its path from.
pub const SEEN_MAX: usize = 8192;
/// A bash sleep this long or longer while workers run gets the sleep hint.
pub const SLEEP_POLL_MIN_S: f64 = 5;

/// One call of the batch as the note sources see it: its masked result.
pub const Call = struct {
    name: []const u8,
    args_json: []const u8,
    text: []const u8,
    is_error: bool,
    /// The calls a script made (codemode).
    nested: []const Nested = &.{},
};

pub const Nested = @import("../codemode/catalog.zig").Nested;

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
        /// The workers of this agent that are queued, run or sleep.
        live_children: *const fn (context: *anyopaque) u32,
        /// The status lines of the workers that changed since the last push.
        status: *const fn (context: *anyopaque, arena: Allocator) Allocator.Error![]const u8,
        /// The focus note of the batch.
        focus: *const fn (
            context: *anyopaque,
            arena: Allocator,
            calls: []const Call,
        ) Allocator.Error![]const u8,
        /// The supervisor steers that arrived before this request boundary.
        take_steers: TakeSteers = none_steers,
        /// The other unread mail as one delivery's text; "" when none.
        take_mail: TakeMail = none_mail,
        /// The live task anchor, borrowed until the next focus update.
        fold_anchor: *const fn (context: *anyopaque) []const u8 = none_anchor,

        const TakeSteers = *const fn (*anyopaque, Allocator) Allocator.Error![]const []const u8;
        const TakeMail = *const fn (*anyopaque, Allocator) Allocator.Error![]const u8;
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

fn none_mail(_: *anyopaque, _: Allocator) Allocator.Error![]const u8 {
    return "";
}

fn none_anchor(_: *anyopaque) []const u8 {
    return "";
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

// The argument notes.

pub const Args = struct {
    /// The arguments the tool gets.
    json: []const u8,
    /// What was decided about them; "" when nothing.
    note: []const u8 = "",
};

/// The arguments of a call as the model streamed them. A key given twice keeps its last
/// non-empty value (most JSON readers keep the last); when the values differ, the note says so.
/// Other text goes on as it came.
pub fn check_args(arena: Allocator, text: []const u8) Allocator.Error!Args {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .{ .json = text };
    if (std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{})) |_| {
        return .{ .json = text };
    } else |err| switch (err) {
        error.DuplicateField => {},
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .json = text },
    }
    var dups: std.ArrayList([]const u8) = .empty;
    const value = (try keep_last(arena, trimmed, &dups)) orelse return .{ .json = text };
    if (value != .object) return .{ .json = text };
    const json = try std.json.Stringify.valueAlloc(arena, value, .{});
    if (dups.items.len == 0) return .{ .json = json };
    var names: std.ArrayList(u8) = .empty;
    for (dups.items, 0..) |name, index| {
        for (dups.items[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier, name)) break;
        } else {
            if (names.items.len > 0) try names.appendSlice(arena, ", ");
            try names.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, name, .{}));
        }
    }
    const note = try arena.print("note: the arguments gave the key {s} more than once with " ++
        "different values; the last non-empty value was used.", .{names.items});
    return .{ .json = json, .note = note };
}

const Frame = struct {
    value: std.json.Value,
    /// The key whose value comes next (objects only).
    key: ?[]const u8 = null,
};

/// The value of `text` with each key given twice kept once; `dups` gets the keys whose values
/// differ. Null: not one JSON value, or nested deeper than ARGS_DEPTH_MAX.
fn keep_last(
    arena: Allocator,
    text: []const u8,
    dups: *std.ArrayList([]const u8),
) Allocator.Error!?std.json.Value {
    var scanner: std.json.Scanner = .initCompleteInput(arena, text);
    var stack: std.ArrayList(Frame) = .empty;
    // Each token takes at least one byte.
    for (0..text.len + 1) |_| {
        const token = scanner.nextAlloc(arena, .alloc_always) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        var value: std.json.Value = switch (token) {
            .object_begin, .array_begin => {
                if (stack.items.len == ARGS_DEPTH_MAX) return null;
                const empty: std.json.Value = if (token == .object_begin)
                    .{ .object = .empty }
                else
                    .{ .array = .init(arena) };
                try stack.append(arena, .{ .value = empty });
                assert(stack.items.len <= ARGS_DEPTH_MAX);
                continue;
            },
            .allocated_string => |string| value: {
                if (stack.items.len > 0) {
                    const top = &stack.items[stack.items.len - 1];
                    if (top.value == .object and top.key == null) {
                        top.key = string;
                        continue;
                    }
                }
                break :value .{ .string = string };
            },
            .allocated_number => |number| .{ .number_string = number },
            .true => .{ .bool = true },
            .false => .{ .bool = false },
            .null => .null,
            .object_end, .array_end => (stack.pop() orelse return null).value,
            else => return null,
        };
        if (stack.items.len == 0) {
            const after = scanner.next() catch return null;
            return if (after == .end_of_document) value else null;
        }
        const top = &stack.items[stack.items.len - 1];
        switch (top.value) {
            .array => |*array| {
                assert(top.key == null);
                try array.append(value);
            },
            .object => |*object| {
                const key = top.key orelse return null;
                top.key = null;
                const entry = try object.getOrPut(arena, key);
                if (entry.found_existing) {
                    const old = entry.value_ptr.*;
                    const old_text = try std.json.Stringify.valueAlloc(arena, old, .{});
                    const new_text = try std.json.Stringify.valueAlloc(arena, value, .{});
                    if (!std.mem.eql(u8, old_text, new_text)) try dups.append(arena, key);
                    if (empty_value(value) and !empty_value(old)) value = old;
                }
                entry.value_ptr.* = value;
            },
            else => unreachable,
        }
    }
    return null;
}

fn empty_value(value: std.json.Value) bool {
    return switch (value) {
        .null => true,
        .string => |string| std.mem.trim(u8, string, " \t\r\n").len == 0,
        .array => |array| array.items.len == 0,
        .object => |object| object.count() == 0,
        else => false,
    };
}

// The chain hint.

/// A pair of direct calls in two requests in a row that one codemode script does in one.
pub const Pattern = enum {
    edit_check,
    check_test,
    send_wait,
    claim_edit,
    grep_read,
    step_next,
    read_chain,
};

pub const PATTERN_TEXT = std.EnumArray(Pattern, []const u8).init(.{
    .edit_check = "hint: next time in one codemode script: tools.edit{...}; " ++
        "local ok,o=check{paths={p}}",
    .check_test = "hint: next time in one codemode script: local ok,o=check{paths={p}}; text(ok " ++
        "and tools.bash{command=\"<test>\"} or o)",
    .send_wait = "hint: only when blocked or asked to wait: send then wait_workers in one " ++
        "codemode script; main delegates and stays available",
    .claim_edit = "hint: next time in one codemode script: claim{paths={p}}; " ++
        "tools.edit{path=p,...}; check{paths={p}}",
    .grep_read = "hint: next time in one codemode script: text(around{path=p,pattern=...}) " ++
        "reads each grep hit with context",
    .step_next = "hint: next time in one codemode script: local s=step_done{step=n}; " ++
        "then the next step's first call",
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
    lsp,
    msg,
    wait,
    worker,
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
            .worker, .msg, .claim, .plan => CHAIN_ACTIONS.get(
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
        const waits = name == .wait or (name == .worker and action == .wait);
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
        if (prev == .plan) return .step_next;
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
            .edit, .write, .check, .grep, .read, .bash, .find, .ls, .lsp => {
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
            .wait, .worker => {},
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
        .read, .grep, .find, .ls, .lsp => true,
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

/// The hint a bash sleep gets while `live` workers of this agent run; "" when none run.
pub fn sleep_hint(arena: Allocator, command: []const u8, live: u32) Allocator.Error![]const u8 {
    if (live == 0 or !is_sleep_poll(command)) return "";
    return arena.print("hint: {d} of your workers run. Their ends and messages come as mail and " ++
        "their changes as [ymir status] lines in tool results: do other work, or end your " ++
        "turn, instead of sleep polls.", .{live});
}

// Tests.

const testing = std.testing;

test "notes: a key given twice keeps its last non-empty value, and the note names it once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const twice = try check_args(arena, "{\"a\":\"x\",\"b\":1,\"a\":\"y\",\"a\":\"z\"}");
    try testing.expectEqualStrings("{\"a\":\"z\",\"b\":1}", twice.json);
    try testing.expectEqualStrings("note: the arguments gave the key \"a\" more than once with " ++
        "different values; the last non-empty value was used.", twice.note);
    // An empty last value keeps the earlier one.
    const empty = try check_args(arena, "{\"path\":\"a.txt\",\"path\":\"\"}");
    try testing.expectEqualStrings("{\"path\":\"a.txt\"}", empty.json);
    try testing.expect(empty.note.len > 0);
    // The same value twice: no note; a nested key counts too.
    const same = try check_args(arena, "{\"a\":1,\"a\":1,\"o\":{\"k\":[1],\"k\":[2]}}");
    try testing.expectEqualStrings("{\"a\":1,\"o\":{\"k\":[2]}}", same.json);
    try testing.expectEqualStrings("note: the arguments gave the key \"k\" more than once with " ++
        "different values; the last non-empty value was used.", same.note);
    // Valid arguments and text that is not JSON go on as they came.
    try testing.expectEqualStrings("{\"a\":1}", (try check_args(arena, "{\"a\":1}")).json);
    try testing.expectEqualStrings("{\"a\":", (try check_args(arena, "{\"a\":")).json);
    try testing.expectEqualStrings("", (try check_args(arena, "{\"a\":1}")).note);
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

test "notes: a bash sleep of 5 s or more while workers run gets the sleep hint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(is_sleep_poll("sleep 5"));
    try testing.expect(is_sleep_poll("make && sleep 30s; ls"));
    try testing.expect(is_sleep_poll("ls | sleep 10"));
    try testing.expect(!is_sleep_poll("sleep 4.5"));
    try testing.expect(!is_sleep_poll("sleep"));
    try testing.expect(!is_sleep_poll("echo sleep 10"));
    try testing.expectEqualStrings("hint: 2 of your workers run. Their ends and messages come " ++
        "as mail and their changes as [ymir status] lines in tool results: do other work, or " ++
        "end your turn, instead of sleep polls.", try sleep_hint(arena, "sleep 10", 2));
    try testing.expectEqualStrings("", try sleep_hint(arena, "sleep 10", 0));
    try testing.expectEqualStrings("", try sleep_hint(arena, "sleep 1", 2));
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
