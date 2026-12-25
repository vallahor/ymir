//! The one method table of the session API: each method with its level, its direction, its
//! flags and who serves it. Dispatch, the advertised method list and the checks read it.

const std = @import("std");

/// Rights of a client, least first.
pub const Level = enum(u8) {
    view,
    mail,
    drive,
    admin,
};

pub const Side = enum(u8) {
    /// A client sends the request and the server answers.
    client,
    /// The server sends it to clients (asks and the `event` notification).
    server,
};

pub const Flags = bitpack struct(u8) {
    /// No id and no reply.
    notification: bool = false,
    /// The reply carries the seq of its event; `client_request_id` applies.
    mutating: bool = false,
    /// Needs `capabilities.experimental`.
    experimental: bool = false,
    reserved: u5 = 0,
};

/// Who answers a client request of the method.
pub const Served = enum(u8) {
    /// Nobody: the request gets `unsupported`.
    none,
    host,
    runner,
};

pub const Method = struct {
    name: []const u8,
    level: Level,
    side: Side,
    flags: Flags,
    served: Served,
};

const mutating: Flags = .{ .mutating = true };
const experimental: Flags = .{ .experimental = true };
const notification: Flags = .{ .notification = true };
const notification_experimental: Flags = .{ .notification = true, .experimental = true };
const mutating_experimental: Flags = .{ .mutating = true, .experimental = true };

fn entry(name: []const u8, level: Level, side: Side, flags: Flags, served: Served) Method {
    return .{ .name = name, .level = level, .side = side, .flags = flags, .served = served };
}

pub const table = [_]Method{
    entry("initialize", .view, .client, .{}, .host),
    entry("initialized", .view, .client, notification, .host),
    entry("event", .view, .server, notification, .none),
    entry("session/read", .view, .client, .{}, .runner),
    entry("session/subscribe", .view, .client, .{}, .host),
    entry("session/unsubscribe", .view, .client, .{}, .host),
    entry("session/items", .view, .client, .{}, .runner),
    entry("session/update", .admin, .client, mutating, .runner),
    entry("session/stats", .view, .client, .{}, .runner),
    entry("session/policy_log", .view, .client, .{}, .runner),
    entry("session/end", .admin, .client, .{}, .none),
    entry("project/sessions", .view, .client, .{}, .host),
    entry("session/create", .admin, .client, mutating, .host),
    entry("session/close", .drive, .client, .{}, .host),
    entry("session/export", .view, .client, .{}, .runner),
    entry("turn/start", .drive, .client, mutating, .runner),
    entry("turn/interrupt", .drive, .client, mutating, .runner),
    entry("queue/list", .view, .client, .{}, .runner),
    entry("queue/cancel", .drive, .client, mutating, .runner),
    entry("queue/update", .drive, .client, mutating, .runner),
    entry("queue/clear", .drive, .client, mutating, .runner),
    entry("command/exec", .drive, .client, mutating, .runner),
    entry("command/interrupt", .drive, .client, mutating, .runner),
    entry("model/list", .view, .client, .{}, .runner),
    entry("commands/list", .view, .client, .{}, .runner),
    entry("files/history", .view, .client, .{}, .runner),
    entry("files/undo", .drive, .client, mutating, .runner),
    entry("skills/set", .admin, .client, mutating, .runner),
    entry("context/compact", .drive, .client, mutating, .runner),
    entry("context/fold", .drive, .client, mutating, .none),
    entry("session/fork", .admin, .client, .{}, .host),
    entry("session/revert", .admin, .client, mutating, .none),
    entry("session/unrevert", .admin, .client, mutating, .none),
    entry("context/attach", .drive, .client, mutating, .none),
    entry("subagents/list", .view, .client, .{}, .host),
    entry("subagents/start", .admin, .client, .{}, .host),
    entry("subagents/resume", .admin, .client, .{}, .host),
    entry("subagents/pause", .admin, .client, .{}, .host),
    entry("subagents/cancel", .admin, .client, .{}, .host),
    entry("subagents/discard", .admin, .client, .{}, .host),
    entry("subagents/set_model", .admin, .client, .{}, .host),
    entry("plan/read", .view, .client, .{}, .host),
    entry("inbox/list", .view, .client, .{}, .host),
    entry("inbox/release", .drive, .client, mutating, .none),
    entry("x-ymir/continuation", .drive, .client, experimental, .runner),
    entry("mail/send", .mail, .client, .{}, .none),
    entry("mail/call", .mail, .client, .{}, .none),
    entry("mail/reply", .mail, .client, .{}, .none),
    entry("participants/list", .view, .client, .{}, .host),
    entry("share/create", .admin, .client, .{}, .none),
    entry("share/list", .admin, .client, .{}, .none),
    entry("share/revoke", .admin, .client, .{}, .none),
    entry("settings/read", .view, .client, .{}, .runner),
    // Drive for scope session; scopes project and global need admin.
    entry("settings/write", .drive, .client, mutating, .runner),
    entry("settings/schema", .view, .client, .{}, .runner),
    entry("request/approval", .drive, .server, .{}, .none),
    entry("request/dialog", .drive, .server, .{}, .none),
    entry("request/respond", .drive, .client, mutating, .runner),
    entry("fs/list", .view, .client, .{}, .none),
    entry("fs/read", .view, .client, .{}, .runner),
    entry("fs/write", .drive, .client, .{}, .none),
    entry("vcs/status", .view, .client, .{}, .runner),
    entry("vcs/diff", .view, .client, .{}, .runner),
    entry("x-ymir/pty/open", .drive, .client, experimental, .none),
    entry("x-ymir/pty/write", .drive, .client, experimental, .none),
    entry("x-ymir/pty/resize", .drive, .client, experimental, .none),
    entry("x-ymir/mcp/inspect", .view, .client, experimental, .runner),
    entry("x-ymir/mcp/reload", .drive, .client, mutating_experimental, .runner),
    entry("x-ymir/plugin/inspect", .view, .client, experimental, .runner),
    entry("x-ymir/plugin/reload", .drive, .client, mutating_experimental, .runner),
    entry("x-ymir/plugin/command", .drive, .client, mutating_experimental, .runner),
    // The user's plugin install and consent for a project's working tree: admin, as the CLI.
    entry("x-ymir/plugin/set", .admin, .client, experimental, .host),
    entry("x-ymir/settings/reload", .drive, .client, mutating_experimental, .runner),
    entry("x-ymir/payload", .view, .client, experimental, .runner),
    entry("x-ymir/oracle", .drive, .client, experimental, .none),
    entry("x-ymir/continue_at", .drive, .client, experimental, .none),
    entry("x-ymir/usage", .view, .client, experimental, .runner),
    entry("x-ymir/usage.summary", .view, .client, experimental, .runner),
    entry("x-ymir/usage.price_override", .admin, .client, experimental, .runner),
    entry("x-ymir/usage.price_refresh", .admin, .client, experimental, .runner),
    // The project's backlog (subagent/backlog.zig). Its event is not stored, so no reply has a seq.
    entry("x-ymir/backlog/list", .view, .client, experimental, .runner),
    entry("x-ymir/backlog/answer", .drive, .client, experimental, .runner),
    entry("x-ymir/backlog/set", .drive, .client, experimental, .runner),
    entry("x-ymir/backlog/clear", .drive, .client, experimental, .runner),
    // The file finder of clients (`@`): the project's files ranked for a query.
    entry("x-ymir/files/find", .view, .client, experimental, .runner),
    // The symbol finder of clients (`@path:symbol`): the definitions of a mention's files.
    entry("x-ymir/symbols/find", .view, .client, experimental, .runner),
    // Whether paths name project files the read policy allows: the GUI's ref chips and links.
    entry("x-ymir/fs/exists", .view, .client, experimental, .runner),
    // The project's languages and their grammars; the user's install of pinned grammars.
    entry("x-ymir/grammars/status", .view, .client, experimental, .runner),
    entry("x-ymir/grammars/install", .drive, .client, experimental, .runner),
    // The built-in providers with their key state; a key set or removed in ymir's env file.
    entry("x-ymir/providers/list", .view, .client, experimental, .runner),
    entry("x-ymir/providers/key", .admin, .client, experimental, .runner),
    // The ChatGPT sign-in in the browser, and its sign-out: they write ymir's env file.
    entry("x-ymir/providers/signin", .admin, .client, experimental, .runner),
    // A custom OpenAI-compatible provider added, changed or removed in ymir's env file.
    entry("x-ymir/providers/custom", .admin, .client, experimental, .runner),
    // "Refresh models": the list of a provider's API, read with its key.
    entry("x-ymir/providers/models", .view, .client, experimental, .runner),
    // Multi-key / multi-subscription credential pool, failover rules and safety rails.
    entry("x-ymir/providers/pool", .admin, .client, experimental, .host),
    // GUI host operations: session trash/untrash, persisted open sessions, quit/cleanup summary,
    // subagent cleanup resolution and worktree creation.
    entry("x-ymir/session/trash", .admin, .client, experimental, .host),
    entry("x-ymir/session/untrash", .admin, .client, experimental, .host),
    entry("x-ymir/session/reload", .drive, .client, experimental, .host),
    // The timeline of the session and its runs: the Profiler.
    entry("x-ymir/session/profile", .view, .client, experimental, .runner),
    // Any session of a project by id, or by a text of its title or id.
    entry("x-ymir/sessions/find", .view, .client, experimental, .host),
    entry("x-ymir/sessions/open", .drive, .client, experimental, .host),
    entry("x-ymir/host/summary", .view, .client, experimental, .host),
    entry("x-ymir/host/shutdown", .admin, .client, experimental, .host),
    entry("x-ymir/host/closing", .view, .server, notification_experimental, .none),
    entry("x-ymir/subagents/cleanup", .admin, .client, experimental, .host),
    // Settings > Subagents: the runs at once of every project's scheduler (kv `limits`).
    entry("x-ymir/subagents/limits", .admin, .client, experimental, .host),
    entry("workflow/catalog", .view, .client, experimental, .host),
    entry("workflow/get", .view, .client, experimental, .host),
    entry("workflow/validate", .view, .client, experimental, .host),
    entry("workflow/save", .admin, .client, experimental, .host),
    entry("workflow/start", .admin, .client, experimental, .host),
    entry("workflow/control", .admin, .client, experimental, .host),
    entry("x-ymir/worktree/create", .admin, .client, experimental, .host),
    entry("x-ymir/worktree/list", .view, .client, experimental, .host),
    entry("x-ymir/worktree/branches", .view, .client, experimental, .host),
    entry("x-ymir/worktree/remove", .admin, .client, experimental, .host),
    entry("x-ymir/worktree/merge", .admin, .client, experimental, .host),
    entry("x-ymir/git/panel", .view, .client, experimental, .host),
    entry("x-ymir/git/action", .admin, .client, experimental, .host),
};

/// A method of `table`: the tag is the method name and the value is its position in `table`.
/// Decode a name once with `find`; dispatch with `switch`; encode with `@tagName`.
pub const Index = blk: {
    var names: [table.len][]const u8 = undefined;
    for (table, 0..) |method, position| names[position] = method.name;
    break :blk @Enum(u8, .exhaustive, &names, &std.simd.iota(u8, table.len));
};

const by_name = blk: {
    var pairs: [table.len]struct { []const u8, Index } = undefined;
    for (table, 0..) |method, position|
        pairs[position] = .{ method.name, @fromBackingInt(position) };
    break :blk std.StaticStringMap(Index).initComptime(pairs);
};

/// The table entry of a method name; null for a method the API does not name.
pub fn find(name: []const u8) ?Index {
    return by_name.get(name);
}

pub fn get(index: Index) Method {
    return table[@backingInt(index)];
}

/// The methods a server advertises in `capabilities.methods`: the client requests that someone
/// serves, in table order. Notifications are left out, because they get no reply.
pub const advertised = advertised_list(false);
const advertised_with_usage = advertised_list(true);

pub fn advertised_for(provider_usage: bool) []const []const u8 {
    return if (provider_usage) advertised_with_usage else advertised;
}

fn advertised_list(comptime provider_usage: bool) []const []const u8 {
    comptime {
        var names: [table.len][]const u8 = undefined;
        var count: usize = 0;
        for (table, 0..) |method, position| {
            const index: Index = @fromBackingInt(position);
            if (index == .@"x-ymir/usage" and !provider_usage) continue;
            if (method.side == .client and method.served != .none and !method.flags.notification) {
                names[count] = method.name;
                count += 1;
            }
        }
        const final = names[0..count].*;
        return &final;
    }
}

comptime {
    // The duplicate check compares each pair of names.
    @setEvalBranchQuota(table.len * table.len * 64);
    std.debug.assert(table.len <= std.math.maxInt(u8));
    for (table, 0..) |method, position| {
        if (method.side == .server) std.debug.assert(method.served == .none);
        for (table[0..position]) |earlier| {
            if (std.mem.eql(u8, earlier.name, method.name))
                @compileError("method twice: " ++ method.name);
        }
    }
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "methods: table lookups and the advertised list" {
    const testing = std.testing;
    // 119: 113 plus the six `workflow/*` methods.
    try testing.expectEqual(@as(usize, 119), table.len);
    const start = get(find("turn/start").?);
    try testing.expectEqual(Served.runner, start.served);
    try testing.expect(start.flags.mutating);
    try testing.expectEqual(Level.drive, start.level);
    try testing.expect(find("turn/steer") == null);
    try testing.expect(find("nope/never") == null);
    try testing.expectEqual(Index.@"turn/start", find("turn/start").?);
    try testing.expectEqualStrings("turn/start", @tagName(Index.@"turn/start"));
    try testing.expectEqual(Served.runner, get(find("session/items").?).served);
    try testing.expectEqual(Served.runner, get(find("x-ymir/settings/reload").?).served);
    try testing.expectEqual(Served.host, get(find("subagents/start").?).served);
    try testing.expectEqual(Served.host, get(find("subagents/cancel").?).served);
    try testing.expectEqual(Served.host, get(find("subagents/set_model").?).served);
    try testing.expectEqual(Served.host, get(find("plan/read").?).served);
    // 94: 88 plus the six `workflow/*` methods.
    try testing.expectEqual(Served.runner, get(find("vcs/status").?).served);
    try testing.expectEqual(@as(usize, 94), advertised.len);
    const usage_summary_method = get(find("x-ymir/usage.summary").?);
    try testing.expectEqual(Level.view, usage_summary_method.level);
    try testing.expect(usage_summary_method.flags.experimental);
    try testing.expect(!usage_summary_method.flags.mutating);
    try testing.expectEqual(Served.runner, usage_summary_method.served);
    for ([_][]const u8{
        "x-ymir/usage.price_override",
        "x-ymir/usage.price_refresh",
    }) |name| {
        const method = get(find(name).?);
        try testing.expectEqual(Level.admin, method.level);
        try testing.expect(method.flags.experimental);
        try testing.expectEqual(Served.runner, method.served);
    }
    for ([_][]const u8{
        "x-ymir/session/trash",
        "x-ymir/session/untrash",
        "x-ymir/subagents/cleanup",
        "x-ymir/subagents/limits",
        "x-ymir/worktree/create",
        "x-ymir/worktree/remove",
        "x-ymir/worktree/merge",
        "x-ymir/git/action",
        "workflow/save",
        "workflow/start",
        "workflow/control",
    }) |name| {
        const admin_gui = get(find(name).?);
        try testing.expectEqual(Level.admin, admin_gui.level);
        try testing.expect(admin_gui.flags.experimental);
        try testing.expectEqual(Served.host, admin_gui.served);
    }
    for ([_][]const u8{
        "x-ymir/worktree/list",
        "x-ymir/worktree/branches",
        "x-ymir/git/panel",
        "workflow/catalog",
        "workflow/get",
        "workflow/validate",
        "x-ymir/sessions/find",
    }) |name| {
        const view_gui = get(find(name).?);
        try testing.expectEqual(Level.view, view_gui.level);
        try testing.expect(view_gui.flags.experimental);
        try testing.expectEqual(Served.host, view_gui.served);
    }
    const session_reload = get(find("x-ymir/session/reload").?);
    try testing.expectEqual(Level.drive, session_reload.level);
    try testing.expect(session_reload.flags.experimental);
    try testing.expect(!session_reload.flags.mutating);
    try testing.expectEqual(Served.host, session_reload.served);
    try testing.expectEqual(Level.drive, get(find("x-ymir/sessions/open").?).level);
    try testing.expectEqual(Served.host, get(find("x-ymir/sessions/open").?).served);
    try testing.expectEqual(Level.view, get(find("x-ymir/host/summary").?).level);
    try testing.expectEqual(Served.host, get(find("x-ymir/host/summary").?).served);
    const host_shutdown = get(find("x-ymir/host/shutdown").?);
    try testing.expectEqual(Level.admin, host_shutdown.level);
    try testing.expect(host_shutdown.flags.experimental);
    try testing.expectEqual(Served.host, host_shutdown.served);
    const host_closing = get(find("x-ymir/host/closing").?);
    try testing.expectEqual(Side.server, host_closing.side);
    try testing.expect(host_closing.flags.notification);
    try testing.expect(host_closing.flags.experimental);
    try testing.expectEqual(Served.none, host_closing.served);
    for ([_][]const u8{
        "x-ymir/net/list",
        "x-ymir/net/get",
        "x-ymir/net/edit",
        "x-ymir/net/control",
    }) |name| {
        try testing.expectEqual(@as(?Index, null), find(name));
    }
    // The runner answers it: it holds the session's project root and read policy.
    const exists = get(find("x-ymir/fs/exists").?);
    try testing.expectEqual(Level.view, exists.level);
    try testing.expect(exists.flags.experimental);
    try testing.expect(!exists.flags.mutating);
    try testing.expectEqual(Served.runner, exists.served);
    // Install, trust and enable change the user's consent: admin, answered by the host.
    try testing.expectEqual(Level.admin, get(find("x-ymir/plugin/set").?).level);
    try testing.expectEqual(Served.host, get(find("x-ymir/plugin/set").?).served);
    try testing.expectEqual(Served.runner, get(.@"session/export").served);
    try testing.expectEqual(Level.view, get(.@"session/export").level);
    try testing.expect(!get(.@"session/export").flags.mutating);
    try testing.expectEqual(Served.runner, get(find("skills/set").?).served);
    try testing.expectEqual(Served.runner, get(find("context/compact").?).served);
    try testing.expectEqual(Served.runner, get(find("x-ymir/providers/signin").?).served);
    try testing.expectEqual(Served.runner, get(find("settings/schema").?).served);
    const finder = get(find("x-ymir/files/find").?);
    try testing.expectEqual(Level.view, finder.level);
    try testing.expect(finder.flags.experimental);
    try testing.expectEqual(Served.runner, finder.served);
    // The backlog methods are x-ymir extensions: experimental, not mutating, served by the runner.
    for ([_][]const u8{
        "x-ymir/backlog/list",
        "x-ymir/backlog/answer",
        "x-ymir/backlog/set",
        "x-ymir/backlog/clear",
    }) |name| {
        const backlog = get(find(name).?);
        try testing.expect(backlog.flags.experimental);
        try testing.expect(!backlog.flags.mutating);
        try testing.expectEqual(Served.runner, backlog.served);
    }
    try testing.expectEqual(Level.view, get(find("x-ymir/backlog/list").?).level);
    // The grammar census is a view; the install drives the store.
    try testing.expectEqual(Level.view, get(find("x-ymir/grammars/status").?).level);
    const install = get(find("x-ymir/grammars/install").?);
    try testing.expectEqual(Level.drive, install.level);
    try testing.expect(install.flags.experimental);
    try testing.expectEqual(Served.runner, install.served);
    try testing.expectEqual(Level.drive, get(find("x-ymir/backlog/answer").?).level);
    // A key goes to the user's env file: admin, as a global settings write.
    try testing.expectEqual(Level.view, get(find("x-ymir/providers/list").?).level);
    try testing.expectEqual(Level.admin, get(find("x-ymir/providers/key").?).level);
    try testing.expectEqual(Level.admin, get(find("x-ymir/providers/signin").?).level);
    try testing.expectEqual(Level.admin, get(find("x-ymir/providers/custom").?).level);
    try testing.expectEqual(Level.view, get(find("x-ymir/providers/models").?).level);
    try testing.expect(find("backlog/list") == null);
    const undo = get(find("files/undo").?);
    try testing.expectEqual(Level.drive, undo.level);
    try testing.expect(undo.flags.mutating);
    try testing.expectEqual(Served.runner, undo.served);
    const history = get(find("files/history").?);
    try testing.expectEqual(Level.view, history.level);
    try testing.expect(!history.flags.mutating);
    try testing.expectEqual(Served.runner, history.served);
    const pool_method = get(find("x-ymir/providers/pool").?);
    try testing.expectEqual(Level.admin, pool_method.level);
    try testing.expectEqual(Served.host, pool_method.served);
    try testing.expectEqualStrings("initialize", advertised[0]);
    for (advertised) |name| {
        try testing.expect(!std.mem.eql(u8, name, "initialized"));
    }
}
