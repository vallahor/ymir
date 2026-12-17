//! Close-name suggestions when `scout` receives a missing file or directory path.
//! Walks up through `Tree` (works for both disk and in-memory trees and respects `read_scope`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const tree_module = @import("tree.zig");
const Tree = tree_module.Tree;
const prompts = @import("../prompts/hints.zig").scout_missing;

const ENTRIES_MAX: u32 = 10_000;
const LISTED_MAX: u32 = 30;
const CLOSE_SHOWN_MAX: u32 = 5;
const NAME_BYTES_MAX: usize = 255;
const DEPTH_MAX: u32 = 64;
const TOPIC_RANK: u32 = 10_000;

const Close = struct {
    name: []const u8,
    distance: u32,

    fn less_than(_: void, a: Close, b: Close) bool {
        if (a.distance != b.distance) return a.distance < b.distance;
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

pub const PREFIX = prompts.PREFIX;

/// Formats the missing-root error together with close names from the nearest existing directory.
/// When `shown_path` is non-empty, appends `: <shown_path>` to the base error line.
pub fn message(
    arena: Allocator,
    tree: Tree,
    path: []const u8,
    shown_path: []const u8,
) Allocator.Error![]const u8 {
    const base = if (shown_path.len > 0)
        try arena.print(PREFIX ++ ": {s}", .{shown_path})
    else
        PREFIX;
    const suffix = try hint(arena, tree, path);
    if (suffix.len == 0) return base;
    return arena.print("{s}{s}", .{ base, suffix });
}

/// Returns `"\nNearest folder that exists: <dir>..."` for a missing `path`, or `""` when no
/// readable existing ancestor directory is available.
pub fn hint(
    arena: Allocator,
    tree: Tree,
    path: []const u8,
) Allocator.Error![]const u8 {
    if (path.len == 0) return "";
    var folder = std.mem.trimEnd(u8, path, "/");
    if (folder.len == 0) return "";
    var want: []const u8 = "";
    var depth: u32 = 0;
    while (depth < DEPTH_MAX) : (depth += 1) {
        want = base_name(folder);
        const up = parent_dir(folder) orelse return "";
        if (std.mem.eql(u8, up, folder)) return "";
        folder = up;
        if ((try tree.denied(arena, folder)).len != 0) return "";
        if (tree.kind(folder)) |k| {
            if (k == .directory) break;
        }
    } else return "";

    const listed = try tree.list(arena, folder, ENTRIES_MAX);
    if (listed.failure != null) return "";

    const wanted = try stem_lower(arena, want);
    var close: std.ArrayList(Close) = .empty;
    var all: std.ArrayList([]const u8) = .empty;
    var visible_count: u32 = 0;
    for (listed.entries) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        const child = try join_child(arena, folder, entry.name);
        if ((try tree.denied(arena, child)).len != 0) continue;
        visible_count += 1;
        const label = if (entry.kind == .directory)
            try std.mem.concat(arena, u8, &.{ entry.name, "/" })
        else
            try arena.dupe(u8, entry.name);
        if (all.items.len < LISTED_MAX) try all.append(arena, label);
        const distance = try closeness(
            arena,
            try stem_lower(arena, entry.name),
            wanted,
        ) orelse continue;
        try close.append(arena, .{ .name = label, .distance = distance });
    }
    const shown = display_folder(tree.checkout, folder);
    if (close.items.len > 0) {
        std.mem.sort(Close, close.items, {}, Close.less_than);
        const names = try arena.alloc([]const u8, @min(close.items.len, CLOSE_SHOWN_MAX));
        for (names, close.items[0..names.len]) |*dst, item| dst.* = item.name;
        return arena.print(
            prompts.NEAREST_CLOSE_FMT,
            .{ shown, try std.mem.join(arena, ", ", names) },
        );
    }
    if (visible_count == 0) {
        return arena.print(prompts.NEAREST_EMPTY_FMT, .{shown});
    }
    if (visible_count > LISTED_MAX) {
        if (shown.len == 0 or std.mem.eql(u8, shown, ".")) {
            return arena.print(prompts.NEAREST_MANY_FMT, .{ shown, visible_count });
        }
        return arena.print(prompts.NEAREST_MANY_PATH_FMT, .{ shown, visible_count, shown });
    }
    std.mem.sort([]const u8, all.items, {}, name_less_than);
    return arena.print(
        prompts.NEAREST_LIST_FMT,
        .{ shown, try std.mem.join(arena, ", ", all.items) },
    );
}

fn parent_dir(path: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, path, ".") or std.mem.eql(u8, path, "/")) return null;
    if (std.mem.findScalarLast(u8, path, '/')) |slash| {
        if (slash == 0) return "/";
        return path[0..slash];
    }
    return ".";
}

fn base_name(path: []const u8) []const u8 {
    if (std.mem.findScalarLast(u8, path, '/')) |slash| return path[slash + 1 ..];
    return path;
}

fn join_child(arena: Allocator, folder: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, folder, ".")) return name;
    if (std.mem.eql(u8, folder, "/")) return arena.print("/{s}", .{name});
    return arena.print("{s}/{s}", .{ folder, name });
}

fn display_folder(checkout: []const u8, folder: []const u8) []const u8 {
    if (checkout.len > 0) {
        if (tree_module.relative(checkout, folder)) |rel| {
            return if (rel.len == 0) "." else rel;
        }
    }
    return folder;
}

fn name_less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn stem_lower(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const base = base_name(name);
    const stem = if (std.mem.findScalarLast(u8, base, '.')) |dot| base[0..dot] else base;
    return std.ascii.allocLowerString(arena, stem);
}

fn closeness(arena: Allocator, s: []const u8, w: []const u8) Allocator.Error!?u32 {
    var distance: u32 = if (s.len <= NAME_BYTES_MAX and w.len <= NAME_BYTES_MAX)
        edit_distance(s, w)
    else
        std.math.maxInt(u16);
    if (w.len >= 3 and (std.mem.find(u8, s, w) != null or (std.mem.find(u8, w, s) != null and
        s.len >= 3))) distance = @min(distance, 1);
    const bare_s = try bare(arena, s);
    const bare_w = try bare(arena, w);
    if (std.mem.eql(u8, bare_s, bare_w)) {
        distance = 0;
    } else if (bare_w.len >= 5 and bare_s.len >= 5 and std.mem.eql(
        u8,
        bare_s[0..5],
        bare_w[0..5],
    )) {
        distance = @min(distance, 2);
    }
    const near_max: u32 = @max(2, @as(u32, @intCast(@min(w.len / 3, NAME_BYTES_MAX))));
    if (distance <= near_max) return distance;
    var token_hits: u32 = 0;
    var words = std.mem.tokenizeAny(u8, w, "_-");
    while (words.next()) |topic| {
        if (topic.len >= 4 and std.mem.find(u8, s, topic[0..4]) != null) {
            token_hits += 1;
            continue;
        }
        if (topic.len >= 3 and (std.mem.findAny(u8, w, "_-") != null or
            std.mem.findAny(u8, s, "_-") != null))
        {
            var s_words = std.mem.tokenizeAny(u8, s, "_-");
            while (s_words.next()) |st| {
                if (std.mem.startsWith(u8, st, topic) or
                    (st.len >= 3 and std.mem.startsWith(u8, topic, st)))
                {
                    token_hits += 1;
                    break;
                }
            }
        }
    }
    if (token_hits > 0) {
        const bonus: u32 = @min(token_hits - 1, 8) * 10;
        return TOPIC_RANK + distance -| bonus;
    }
    return null;
}

fn bare(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, s.len);
    for (s) |c| {
        if (c != '_' and c != '-') out.appendAssumeCapacity(c);
    }
    return out.items;
}

fn edit_distance(s: []const u8, t: []const u8) u32 {
    std.debug.assert(s.len <= NAME_BYTES_MAX and t.len <= NAME_BYTES_MAX);
    var previous: [NAME_BYTES_MAX + 1]u32 = undefined;
    var current: [NAME_BYTES_MAX + 1]u32 = undefined;
    for (0..t.len + 1) |j| previous[j] = @intCast(j);
    for (1..s.len + 1) |i| {
        current[0] = @intCast(i);
        for (1..t.len + 1) |j| {
            const change: u32 = if (s[i - 1] == t[j - 1]) 0 else 1;
            current[j] = @min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + change);
        }
        previous = current;
    }
    return previous[t.len];
}
