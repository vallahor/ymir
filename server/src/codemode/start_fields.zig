//! The start argument order and its diagnostic match the reference.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const FIELDS = [_][]const u8{
    "task",       "kind", "agent", "step",   "plan",     "of",      "scout",
    "scout_skip", "name", "model", "effort", "worktree", "lessons",
};
pub const TEXT = text: {
    var list: []const u8 = "";
    for (FIELDS, 0..) |field, i| list = list ++ (if (i > 0) ", " else "") ++ field;
    break :text list;
};

pub const Form = enum { start, worker_start, coordination };

/// The typed parser handles invalid JSON and bad types. This check names unknown fields.
pub fn unknown(
    arena: Allocator,
    form: Form,
    args_json: []const u8,
) Allocator.Error!?[]const u8 {
    const args = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    if (args != .object) return null;
    var fields: std.ArrayList([]const u8) = .empty;
    for (args.object.keys()) |key| {
        const Known = enum {
            task,
            kind,
            step,
            plan,
            of,
            scout,
            scout_skip,
            name,
            model,
            effort,
            worktree,
            lessons,
            policy,
            group,
            agent,
            goal,
            accept,
            checks,
        };
        if (std.meta.stringToEnum(Known, key)) |field| switch (field) {
            .plan => if (form == .coordination) continue,
            .group => if (form != .coordination) continue,
            .task,
            .kind,
            .agent,
            .step,
            .of,
            .scout,
            .scout_skip,
            .name,
            .model,
            .effort,
            .worktree,
            .lessons,
            .policy,
            .goal,
            .accept,
            .checks,
            => continue,
        };
        try fields.append(arena, key);
    }
    if (fields.items.len == 0) return null;
    std.mem.sort([]const u8, fields.items, {}, less_than);
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}: ", .{switch (form) {
        .start, .coordination => "start",
        .worker_start => "worker_start",
    }});
    for (fields.items, 0..) |key, i| {
        if (i != 0) try out.appendSlice(arena, "; ");
        try out.print(arena, "unknown field {s}", .{key});
    }
    if (!args.object.contains("task")) try out.appendSlice(arena, "; task is required");
    try out.appendSlice(arena, "; fields: " ++ TEXT);
    return out.items;
}

/// The net forms of start: start{net=<markdown>, tokens?} and start{net_strategy=NAME, tokens?}.
pub const NetForm = enum { net, net_strategy };

/// A net form of start takes only its own field and tokens; null: no problem. The static check
/// and the run give the same text.
pub fn net_problem(
    arena: Allocator,
    form: NetForm,
    keys: []const []const u8,
) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (keys) |key| {
        if (std.mem.eql(u8, key, "tokens") or std.mem.eql(u8, key, @tagName(form))) continue;
        const separator = if (out.items.len == 0) "" else "; ";
        try out.print(arena, "{s}unknown field {s}", .{ separator, key });
    }
    if (out.items.len == 0) return null;
    return try arena.print("start: {s}; fields: {t}, tokens", .{ out.items, form });
}

fn less_than(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}
