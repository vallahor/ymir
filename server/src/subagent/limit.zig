//! The limit route. The scheduler sends each `run_start` and `start_subagent` request and each
//! usage event to every enabled `limit` plugin as the operation `limit.<id>`; a plugin answers
//! `{"decision":"continue"|"hold"|"stop"|"refuse","reason":TEXT}`. The core has no budget of
//! its own: with no limit plugin, nothing stops for usage.
//!
//! The answer text enters here, through one enum lookup; an unknown decision, a bad answer or
//! a failed call is `continue` with the failure as its reason, so a plugin cannot hide a run.
//! The strictest decision wins (`refuse` > `stop` > `hold` > `continue`). Each answer is one
//! audit row in project.db (`event`, kind `limit`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const invoke = @import("../plugin/invoke.zig");
const registry_module = @import("../plugin/registry.zig");
const Host = @import("../plugin/host.zig");
const protocol = @import("../wire/protocol.zig");

/// The decisions in strictness order: a higher value wins.
pub const Decision = enum(u8) { @"continue", hold, stop, refuse };

pub const RequestKind = enum { run_start, start_subagent, usage };

/// The `kind` of the rows in project.db's `event` table; the audit rows are `limit`.
pub const EventKind = @import("db.zig").EventKind;

/// The most limit descriptors one route asks.
pub const TARGETS_MAX: u32 = registry_module.PLUGINS_MAX;
/// The longest reason kept of one answer; a longer one is cut.
pub const REASON_BYTES_MAX: u32 = 1024;
/// The operation prefix of a limit call.
pub const OPERATION_PREFIX = "limit.";

/// One plugin's answer to one request or event.
pub const Answer = struct {
    plugin: []const u8,
    limit: []const u8,
    decision: Decision,
    reason: []const u8,
    /// The call failed or its answer was not valid: `decision` is continue and `reason` says why.
    failed: bool = false,
};

/// One enabled limit descriptor and the plugin that answers it.
pub const Target = struct {
    plugin_id: []const u8,
    limit_id: []const u8,
    plugin: invoke,
};

/// A loaded plugin by its id.
pub const Named = struct { id: []const u8, plugin: invoke };

/// The scheduler's seam: it asks the hook and acts on the answers.
pub const Hook = struct {
    context: *anyopaque,
    /// One answer per limit; their strings live in `arena`.
    ask_fn: *const fn (context: *anyopaque, arena: Allocator, input: []const u8) Allocator
        .Error![]const Answer,

    pub fn ask(hook: Hook, arena: Allocator, input: []const u8) Allocator.Error![]const Answer {
        return hook.ask_fn(hook.context, arena, input);
    }
};

/// The start request a plugin reads.
pub const Start = struct {
    run: []const u8,
    session: []const u8,
    parent: []const u8,
    subagent: []const u8,
    model: []const u8,
    task: []const u8,
};

/// The JSON input of a limit call: `{"request":KIND, ...the request or the usage event}`.
pub fn input_of(
    arena: Allocator,
    kind: RequestKind,
    start: ?Start,
    usage: ?*const protocol.UsageData,
) Allocator.Error![]const u8 {
    assert((kind == .usage) == (usage != null));
    const Input = struct { request: RequestKind, start: ?Start, usage: ?*const protocol.UsageData };
    return std.json.Stringify.valueAlloc(
        arena,
        Input{ .request = kind, .start = start, .usage = usage },
        .{ .emit_null_optional_fields = false },
    );
}

/// Asks every target in order; a call that fails is a `continue` answer with the reason.
pub const Route = struct {
    targets: []const Target,

    pub fn hook(route: *Route) Hook {
        return .{ .context = route, .ask_fn = ask };
    }

    fn ask(
        context: *anyopaque,
        arena: Allocator,
        input: []const u8,
    ) Allocator.Error![]const Answer {
        const route: *Route = @ptrCast(@alignCast(context));
        const count = @min(route.targets.len, TARGETS_MAX);
        const answers = try arena.alloc(Answer, count);
        for (route.targets[0..count], answers) |target, *answer| {
            const operation = try arena.print(OPERATION_PREFIX ++ "{s}", .{target.limit_id});
            const outcome = try target.plugin.invoke(arena, operation, input);
            answer.* = try answer_of(arena, target, outcome);
        }
        return answers;
    }
};

/// Asks the published `limit` descriptors of a plugin host, in plugin id order, under its
/// lock: a disabled plugin's call fails like any failed call.
pub const PluginsRoute = struct {
    plugins: *Host,

    pub fn hook(route: *PluginsRoute) Hook {
        return .{ .context = route, .ask_fn = ask };
    }

    fn ask(
        context: *anyopaque,
        arena: Allocator,
        input: []const u8,
    ) Allocator.Error![]const Answer {
        const route: *PluginsRoute = @ptrCast(@alignCast(context));
        const plugins = route.plugins;
        plugins.mutex.lockUncancelable(plugins.io);
        defer plugins.mutex.unlock(plugins.io);
        var answers: std.ArrayList(Answer) = .empty;
        for (plugins.registry.entries) |entry| {
            if (entry.descriptor != .limit) continue;
            if (answers.items.len == TARGETS_MAX) break;
            const target: Target = .{
                .plugin_id = entry.plugin,
                .limit_id = entry.descriptor.limit.id,
                .plugin = undefined,
            };
            const outcome: invoke.Outcome = if (active_of(plugins, entry.plugin)) |plugin| blk: {
                const operation = try arena.print(OPERATION_PREFIX ++ "{s}", .{target.limit_id});
                break :blk try plugin.invoke(arena, operation, input);
            } else .{ .is_error = true, .text = "the plugin is not active" };
            try answers.append(arena, try answer_of(arena, target, outcome));
        }
        return answers.items;
    }

    fn active_of(plugins: *Host, id: []const u8) ?invoke {
        for (plugins.active, 0..) |*package, index| {
            if (!std.mem.eql(u8, package.manifest.id, id)) continue;
            if (plugins.revoked.isSet(index)) return null;
            return package.as_plugin();
        }
        return null;
    }
};

/// The targets of the published `limit` descriptors whose plugin is in `plugins`.
pub fn targets_of(
    arena: Allocator,
    entries: []const registry_module.Entry,
    plugins: []const Named,
) Allocator.Error![]const Target {
    var out: std.ArrayList(Target) = .empty;
    for (entries) |entry| {
        if (entry.descriptor != .limit) continue;
        if (out.items.len == TARGETS_MAX) break;
        for (plugins) |named| {
            if (!std.mem.eql(u8, named.id, entry.plugin)) continue;
            try out.append(arena, .{
                .plugin_id = entry.plugin,
                .limit_id = entry.descriptor.limit.id,
                .plugin = named.plugin,
            });
            break;
        }
    }
    return out.items;
}

/// The answer of one call: its decision and reason, or `continue` with the failure.
pub fn answer_of(arena: Allocator, target: Target, outcome: invoke.Outcome) Allocator.Error!Answer {
    var answer: Answer = .{
        .plugin = target.plugin_id,
        .limit = target.limit_id,
        .decision = .@"continue",
        .reason = "",
        .failed = true,
    };
    if (outcome.is_error) {
        answer.reason = try arena.print("the limit call failed: {s}", .{cut(outcome.text)});
        return answer;
    }
    const Wire = struct { decision: []const u8, reason: []const u8 = "" };
    const parsed = std.json.parseFromSliceLeaky(
        Wire,
        arena,
        outcome.text,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            answer.reason = try arena.print(
                "the limit answer is not valid: {s}",
                .{cut(outcome.text)},
            );
            return answer;
        },
    };
    const decision = std.meta.stringToEnum(Decision, parsed.decision) orelse {
        answer.reason = try arena.print(
            "the limit answer has the unknown decision \"{s}\"",
            .{cut(parsed.decision)},
        );
        return answer;
    };
    answer.decision = decision;
    answer.reason = cut(parsed.reason);
    answer.failed = false;
    return answer;
}

/// The strictest decision of `answers`; `continue` when there is none.
pub fn strictest(answers: []const Answer) Decision {
    var out: Decision = .@"continue";
    for (answers) |answer| {
        if (@backingInt(answer.decision) > @backingInt(out)) out = answer.decision;
    }
    return out;
}

/// Every reason that is not a plain `continue`, one after another:
/// `<plugin>/<limit> <decision>: <reason>`, joined by "; ". Empty when there is none.
pub fn reasons_text(arena: Allocator, answers: []const Answer) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (answers) |answer| {
        if (answer.decision == .@"continue" and !answer.failed) continue;
        if (out.written().len > 0) out.writer.writeAll("; ") catch return error.OutOfMemory;
        out.writer.print(
            "{s}/{s} {t}: {s}",
            .{ answer.plugin, answer.limit, answer.decision, answer.reason },
        ) catch return error.OutOfMemory;
    }
    return out.written();
}

/// Writes one audit row of `answer` for run `run` (empty: a start that was refused before it
/// had a row, then the row names the run id it asked for).
pub fn audit_write(
    db: sqlite.Db,
    scratch: Allocator,
    at_ms: i64,
    run: []const u8,
    kind: RequestKind,
    answer: Answer,
) (sqlite.Error || Allocator.Error)!void {
    const Row = struct {
        plugin: []const u8,
        limit: []const u8,
        request: RequestKind,
        decision: Decision,
        reason: []const u8,
        failed: bool,
    };
    const text = try std.json.Stringify.valueAlloc(scratch, Row{
        .plugin = answer.plugin,
        .limit = answer.limit,
        .request = kind,
        .decision = answer.decision,
        .reason = answer.reason,
        .failed = answer.failed,
    }, .{});
    var statement = try db.prepare("INSERT INTO event (at, run, kind, text) VALUES (?, ?, ?, ?)");
    defer statement.finalize();
    try statement.bind_int(1, at_ms);
    try statement.bind_text(2, run);
    try statement.bind_text(3, @tagName(EventKind.limit));
    try statement.bind_text(4, text);
    const has_row = try statement.step();
    assert(!has_row);
}

/// The audit rows of `run`, oldest first: their JSON texts, in `arena`.
pub fn audit_read(
    db: sqlite.Db,
    arena: Allocator,
    run: []const u8,
) (sqlite.Error || Allocator.Error)![]const []const u8 {
    var statement = try db.prepare(
        "SELECT text FROM event WHERE run = ? AND kind = ? ORDER BY seq LIMIT 1024",
    );
    defer statement.finalize();
    try statement.bind_text(1, run);
    try statement.bind_text(2, @tagName(EventKind.limit));
    var out: std.ArrayList([]const u8) = .empty;
    while (try statement.step()) try out.append(
        arena,
        try arena.dupe(u8, statement.column_text(0)),
    );
    return out.items;
}

fn cut(text: []const u8) []const u8 {
    if (text.len <= REASON_BYTES_MAX) return text;
    var end: usize = REASON_BYTES_MAX;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

const testing = std.testing;

test "subagents limit: an answer enters through one enum lookup; anything else continues with the reason" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var context: u8 = 0;
    const target: Target = .{ .plugin_id = "p", .limit_id = "cap", .plugin = .{
        .context = &context,
        .invoke_fn = undefined,
    } };
    const stop = try answer_of(
        a,
        target,
        .{ .is_error = false, .text = "{\"decision\":\"stop\",\"reason\":\"over\"}" },
    );
    try testing.expectEqual(Decision.stop, stop.decision);
    try testing.expectEqualStrings("over", stop.reason);
    try testing.expect(!stop.failed);
    const unknown = try answer_of(
        a,
        target,
        .{ .is_error = false, .text = "{\"decision\":\"pause\"}" },
    );
    try testing.expectEqual(Decision.@"continue", unknown.decision);
    try testing.expect(unknown.failed);
    const bad = try answer_of(a, target, .{ .is_error = false, .text = "not json" });
    try testing.expect(bad.failed);
    const failed = try answer_of(a, target, .{ .is_error = true, .text = "boom" });
    try testing.expectEqualStrings("the limit call failed: boom", failed.reason);
    try testing.expectEqual(Decision.@"continue", strictest(&.{}));
    try testing.expectEqual(Decision.refuse, strictest(&.{
        stop,
        .{ .plugin = "q", .limit = "x", .decision = .refuse, .reason = "" },
        failed,
    }));
    try testing.expectEqualStrings(
        "p/cap stop: over; p/cap continue: the limit call failed: boom",
        try reasons_text(a, &.{ stop, failed }),
    );
}
