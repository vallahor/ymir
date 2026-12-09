//! The policy levers of the Claude Code backend. Lever 1: `claude-settings.json`, Claude's own
//! permission rules from ymir's policy (the floor and the deny and ask rules that Claude's rule
//! syntax can express exactly), with the bypass mode disabled when any ask rule exists, so that
//! an ask always reaches ymir's approval. Lever 3: the claude child's sandbox profile, the
//! shells' profile with the network on and Claude's own config trees writable. Lever 2, the
//! `can_use_tool` answer through the policy check, is in `claude.zig`.

const std = @import("std");
const assert = std.debug.assert;
const policy_layers = @import("../policy/layers.zig");
const Policy = policy_layers.Policy;
const Rule = policy_layers.Rule;
const Layer = policy_layers.Layer;
const Profile = @import("../sandbox/profile.zig");

/// The most Bash entries of one exec rule (its `a|b` alternatives multiply).
pub const BASH_ENTRIES_MAX: u32 = 16;
/// The most entries of one list; more are left to the `can_use_tool` check.
pub const ENTRIES_MAX: u32 = 2048;
/// Characters that Claude's gitignore globs read as syntax, or that end a rule.
const GLOB_SYNTAX = "[]{}()\\!\x00";

/// The settings text (owned by the caller's allocator) and whether it disables the bypass.
pub const Settings = struct {
    text: []u8,
    bypass_off: bool,

    pub fn deinit(settings: *Settings, gpa: std.mem.Allocator) void {
        gpa.free(settings.text);
        settings.* = undefined;
    }
};

const ListKind = enum { deny, ask };

/// The `claude_attribution` setting. inherit and on add nothing, so Claude's own settings and
/// defaults decide; off empties the commit and pull request texts and drops the co-author line.
pub const Attribution = enum { inherit, off, on };

/// Claude's settings JSON from `policy`: `{"permissions":{"deny":[..],"ask":[..]}}`, and
/// `"disableBypassPermissionsMode":"disable"` when an ask entry exists. With `attribution` off,
/// also `"attribution":{"commit":"","pr":""}` and `"includeCoAuthoredBy":false` (the older key,
/// for Claude versions that do not read `attribution`).
pub fn build(
    gpa: std.mem.Allocator,
    policy: *const Policy,
    attribution: Attribution,
) std.mem.Allocator.Error!Settings {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var lists: std.EnumArray(ListKind, std.ArrayList([]const u8)) = .initFill(.empty);
    for ([_]Layer{
        .floor,
        .global,
        .project_shared,
        .project_local,
        .session,
        .subagent_chain,
    }) |layer| {
        for (policy.layer_rules(layer)) |*rule| {
            const list_kind: ListKind = switch (rule.decision) {
                .deny => .deny,
                .ask => .ask,
                .allow => continue,
            };
            if (overridden(policy, rule)) continue;
            var entries: std.ArrayList([]const u8) = .empty;
            try rule_entries(scratch, policy, rule, &entries);
            const list = lists.getPtr(list_kind);
            for (entries.items) |entry| {
                if (list.items.len >= ENTRIES_MAX) break;
                if (contains(list.items, entry)) continue;
                try list.append(scratch, entry);
            }
        }
    }
    const bypass_off = lists.get(.ask).items.len > 0;
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const writer = &out.writer;
    const deny = lists.get(.deny).items;
    const ask = lists.get(.ask).items;
    write_settings(writer, deny, ask, bypass_off, attribution) catch return error.OutOfMemory;
    return .{ .text = try out.toOwnedSlice(), .bypass_off = bypass_off };
}

fn write_settings(
    writer: *std.Io.Writer,
    deny: []const []const u8,
    ask: []const []const u8,
    bypass_off: bool,
    attribution: Attribution,
) std.Io.Writer.Error!void {
    try writer.writeAll("{\"permissions\":{\"deny\":");
    try write_list(writer, deny);
    try writer.writeAll(",\"ask\":");
    try write_list(writer, ask);
    if (bypass_off) try writer.writeAll(",\"disableBypassPermissionsMode\":\"disable\"");
    try writer.writeByte('}');
    switch (attribution) {
        .inherit, .on => {},
        .off => try writer.writeAll(
            ",\"attribution\":{\"commit\":\"\",\"pr\":\"\"},\"includeCoAuthoredBy\":false",
        ),
    }
    try writer.writeAll("}\n");
}

fn write_list(writer: *std.Io.Writer, entries: []const []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('[');
    for (entries, 0..) |entry, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("{f}", .{std.json.fmt(entry, .{})});
    }
    try writer.writeByte(']');
}

fn contains(list: []const []const u8, entry: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, entry)) return true;
    }
    return false;
}

/// True when a more local user-owned layer has a rule of the same kind with a weaker decision:
/// it may decide some of the rule's actions otherwise, and Claude, which has no layers, would
/// apply the rule there too. The floor and the narrow layers are never overridden.
fn overridden(policy: *const Policy, rule: *const Rule) bool {
    const above: []const Layer = switch (rule.layer) {
        .global => &.{ .project_local, .session },
        .project_local => &.{.session},
        else => return false,
    };
    for (above) |layer| {
        if (policy.closed.contains(layer)) continue;
        for (policy.layer_rules(layer)) |other| {
            if (other.kind == rule.kind and rule.decision.stronger(other.decision)) return true;
        }
    }
    return false;
}

/// A rule's entries in Claude's syntax; none when Claude cannot say the rule exactly.
fn rule_entries(
    scratch: std.mem.Allocator,
    policy: *const Policy,
    rule: *const Rule,
    out: *std.ArrayList([]const u8),
) std.mem.Allocator.Error!void {
    switch (rule.kind) {
        .exec => try bash_entries(scratch, rule.pattern, out),
        .file_read, .file_write => {
            const tool = if (rule.kind == .file_read) "Read" else "Edit";
            for (policy.globs[rule.glob_start..][0..rule.glob_count]) |glob| {
                // `//<path>` is an absolute path in Claude's rules.
                if (glob.text.len == 0 or glob.text[0] != '/') continue;
                if (std.mem.findAny(u8, glob.text, GLOB_SYNTAX) != null) continue;
                try out.append(scratch, try scratch.print("{s}(/{s})", .{ tool, glob.text }));
            }
        },
        .net, .git, .signal, .secret, .spawn, .msg, .plan, .mcp, .powershell => {},
    }
}

/// An exec pattern as Bash entries: literal words, `a|b` alternatives (one entry each) and a
/// final `*` (a prefix, `:*`). A bare `*` is every command: `Bash`. A word with a glob is not
/// Claude's syntax: none.
pub fn bash_entries(
    scratch: std.mem.Allocator,
    pattern: []const u8,
    out: *std.ArrayList([]const u8),
) std.mem.Allocator.Error!void {
    var words_buffer: [64][]const u8 = undefined;
    var words: std.ArrayList([]const u8) = .initBuffer(&words_buffer);
    var tokens = std.mem.tokenizeScalar(u8, pattern, ' ');
    while (tokens.next()) |word| {
        words.appendBounded(word) catch return;
    }
    if (words.items.len == 0) return;
    const star = std.mem.eql(u8, words.items[words.items.len - 1], "*");
    if (star) words.items.len -= 1;
    if (words.items.len == 0) return out.append(scratch, "Bash");
    var commands: std.ArrayList([]const u8) = .empty;
    try commands.append(scratch, "");
    for (words.items) |word| {
        if (std.mem.findAny(u8, word, "*?()") != null) return;
        var next: std.ArrayList([]const u8) = .empty;
        for (commands.items) |command| {
            var alternatives = std.mem.splitScalar(u8, word, '|');
            while (alternatives.next()) |alternative| {
                if (alternative.len == 0) return;
                if (next.items.len >= BASH_ENTRIES_MAX) return;
                const joined = if (command.len == 0) alternative else try std.mem.concat(
                    scratch,
                    u8,
                    &.{ command, " ", alternative },
                );
                try next.append(scratch, joined);
            }
        }
        commands = next;
    }
    for (commands.items) |command| {
        try out.append(scratch, try scratch.print(
            "Bash({s}{s})",
            .{ command, if (star) ":*" else "" },
        ));
    }
}

/// Claude Code's config and state trees: `config_dir` ($CLAUDE_CONFIG_DIR), else `~/.claude`
/// and `~/.claude.json`; and its data, state and cache folders. In `arena`.
pub fn own_trees(
    arena: std.mem.Allocator,
    home: []const u8,
    config_dir: []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (config_dir.len > 0) {
        try out.append(arena, config_dir);
    } else if (home.len > 0) {
        try out.append(arena, try std.fs.path.join(arena, &.{ home, ".claude" }));
        try out.append(arena, try std.fs.path.join(arena, &.{ home, ".claude.json" }));
    }
    if (home.len > 0) {
        for ([_][]const u8{
            ".local/share/claude",
            ".local/state/claude",
            ".cache/claude",
        }) |tree| {
            try out.append(arena, try std.fs.path.join(arena, &.{ home, tree }));
        }
    }
    return out.items;
}

/// The claude child's profile: the shells' `base`, the network on (Claude calls its API), and
/// `own` writable. The floor's hidden paths inside `own` (Claude's credentials file) stay
/// visible: Claude reads its own login. The list is in `arena`.
pub fn sandbox_profile(
    arena: std.mem.Allocator,
    base: Profile,
    own: []const []const u8,
) std.mem.Allocator.Error!Profile {
    var profile = base;
    profile.net = .{ .mode = .on };
    profile.set_own(own, own);
    var hide: std.ArrayList(Profile.Hide) = .empty;
    for (base.hide) |item| {
        if (!in_own(own, item.path)) try hide.append(arena, item);
    }
    profile.hide = hide.items;
    assert(profile.net.effective() == .on);
    assert(profile.hide.len <= base.hide.len);
    return profile;
}

/// True when `path` is one of `own`, inside one, or a `name.*` sibling of one (an atomic
/// write beside an own file).
fn in_own(own: []const []const u8, path: []const u8) bool {
    for (own) |tree| {
        if (!std.mem.startsWith(u8, path, tree)) continue;
        const rest = path[tree.len..];
        if (rest.len == 0 or rest[0] == '/') return true;
        if (rest[0] == '.' and std.mem.findScalar(u8, rest, '/') == null) return true;
    }
    return false;
}
