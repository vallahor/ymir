//! The texts of a file tool's open failure: the error's word and, for a path that does not
//! exist, the nearest folder that does with its names closest to the missing one, so a guessed
//! path is fixed in one step instead of a listing and a retry.

const std = @import("std");
const Io = std.Io;
const files = @import("files.zig");

/// The entries of the nearest folder that the hint reads at most.
const ENTRIES_MAX: u32 = 10_000;
/// A folder with at most this many entries and no close name lists them all.
const LISTED_MAX: u32 = 30;
/// Close names shown at most.
const CLOSE_SHOWN_MAX: u32 = 5;
/// The bytes of a name the edit distance compares at most; a longer name counts as far.
const NAME_BYTES_MAX: usize = 255;
/// Folders the walk up climbs at most.
const DEPTH_MAX: u32 = 512;
/// Entries the same-name walk reads at most.
const SAME_NAME_ENTRIES_MAX: u32 = 50_000;
/// Same-name paths shown at most.
const SAME_NAME_SHOWN_MAX: u32 = 3;
/// The distance added to a name that only shares a topic word with the missing name: it ranks
/// after every near spelling.
const TOPIC_RANK: u32 = 100;

/// The word of an open failure as the model reads it: the portable error name, or the errno
/// name of the others.
pub fn word(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "Not_Exist",
        error.AccessDenied, error.PermissionDenied => "Permission_Denied",
        error.PathAlreadyExists => "Exist",
        error.NotDir => "ENOTDIR",
        error.IsDir => "EISDIR",
        error.NameTooLong => "ENAMETOOLONG",
        error.SymLinkLoop => "ELOOP",
        error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => "EMFILE",
        error.NoSpaceLeft => "ENOSPC",
        error.NotRegularFile => "not a regular file",
        else => @errorName(err),
    };
}

const Close = struct {
    name: []const u8,
    distance: u32,

    fn less_than(_: void, a: Close, b: Close) bool {
        if (a.distance != b.distance) return a.distance < b.distance;
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

/// For `full` (an absolute, clean path) that does not exist: "\nNearest folder that exists: D.
/// ..." with D as the model reads it; "" when no folder above it exists or opens.
pub fn hint(
    arena: std.mem.Allocator,
    context: *const files.Context,
    full: []const u8,
) error{OutOfMemory}![]const u8 {
    const io = context.io;
    var folder = full;
    var want: []const u8 = "";
    var depth: u32 = 0;
    while (depth < DEPTH_MAX) : (depth += 1) {
        const up = std.fs.path.dirname(folder) orelse return "";
        want = std.fs.path.basename(folder);
        folder = up;
        const stat = Io.Dir.cwd().statFile(io, folder, .{}) catch continue;
        if (stat.kind == .directory) break;
    } else return "";
    var dir = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return "";
    defer dir.close(io);
    const wanted = try stem_lower(arena, want);
    var close: std.ArrayList(Close) = .empty;
    var all: std.ArrayList([]const u8) = .empty;
    var count: u32 = 0;
    var iterator = dir.iterate();
    while (count < ENTRIES_MAX) {
        const entry = (iterator.next(io) catch return "") orelse break;
        count += 1;
        if (std.mem.startsWith(u8, entry.name, ".")) continue;
        const candidate = try std.fs.path.join(arena, &.{ folder, entry.name });
        if (!try files.guess_admits(arena, context, candidate)) continue;
        const name = if (entry.kind == .directory)
            try std.mem.concat(
                arena,
                u8,
                &.{ entry.name, "/" },
            )
        else
            try arena.dupe(u8, entry.name);
        if (all.items.len < LISTED_MAX) try all.append(arena, name);
        const distance = try closeness(
            arena,
            try stem_lower(arena, entry.name),
            wanted,
        ) orelse continue;
        try close.append(arena, .{ .name = name, .distance = distance });
    }
    std.mem.sort(Close, close.items, {}, Close.less_than);
    // A file or folder that moved: the same name elsewhere in the checkout.
    var elsewhere: []const u8 = "";
    if (close.items.len == 0 or close.items[0].distance > 0) {
        const found = try same_name(arena, context, folder, std.fs.path.basename(full));
        if (found.len > 0) elsewhere = try arena.print(
            " Same name elsewhere: {s}.",
            .{try std.mem.join(arena, ", ", found)},
        );
    }
    const shown = files.display(context, folder);
    if (close.items.len == 0) {
        if (count > LISTED_MAX) {
            if (shown.len == 0 or std.mem.eql(u8, shown, ".")) {
                return arena.print(
                    "\nNearest folder that exists: {s} ({d} entries, no close name; " ++
                        "files{{depth=1}} lists them).{s}",
                    .{ shown, count, elsewhere },
                );
            }
            return arena.print(
                "\nNearest folder that exists: {s} ({d} entries, no close name; " ++
                    "files{{path=\"{s}\", depth=1}} lists them).{s}",
                .{ shown, count, shown, elsewhere },
            );
        }
        std.mem.sort([]const u8, all.items, {}, name_less_than);
        return arena.print(
            "\nNearest folder that exists: {s}. It has: {s}.{s}",
            .{ shown, try std.mem.join(arena, ", ", all.items), elsewhere },
        );
    }
    const names = try arena.alloc([]const u8, @min(close.items.len, CLOSE_SHOWN_MAX));
    for (names, close.items[0..names.len]) |*name, item| name.* = item.name;
    return arena.print(
        "\nNearest folder that exists: {s}. Close names there: {s}.{s}",
        .{ shown, try std.mem.join(arena, ", ", names), elsewhere },
    );
}

/// A found path as the model reads it, never an absolute one (a home or a package store folder
/// must not reach a hint): relative to the working folder, `name:part` under the call's library
/// root, `~/part` under the user's home, and else relative to `checkout`, the root of the walk.
fn shown_path(
    arena: std.mem.Allocator,
    context: *const files.Context,
    checkout: []const u8,
    full: []const u8,
) error{OutOfMemory}![]const u8 {
    std.debug.assert(std.fs.path.isAbsolute(full));
    const shown = try files.display_read(arena, context, full);
    if (shown.len == 0) return "./";
    if (!std.fs.path.isAbsolute(shown)) return shown;
    if (context.home.len > 0) {
        if (below(context.home, full)) |part| return arena.print("~/{s}", .{part});
    }
    if (below(checkout, full)) |part| return part;
    return std.fs.path.basename(full);
}

/// The part of `full` after the folder `parent`; null when `full` is not inside it.
fn below(parent: []const u8, full: []const u8) ?[]const u8 {
    if (full.len <= parent.len + 1 or !std.mem.startsWith(u8, full, parent)) return null;
    if (!std.fs.path.isSep(full[parent.len])) return null;
    return full[parent.len + 1 ..];
}

/// The paths named `name` under the git checkout that holds `folder`, breadth first, as the
/// model reads them (`shown_path`), a folder with a `/`; none outside a checkout. Hidden folders
/// and `build` are skipped.
fn same_name(
    arena: std.mem.Allocator,
    context: *const files.Context,
    folder: []const u8,
    name: []const u8,
) error{OutOfMemory}![]const []const u8 {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return &.{};
    const io = context.io;
    var root = folder;
    var depth: u32 = 0;
    while (depth < DEPTH_MAX) : (depth += 1) {
        const git = try std.fs.path.join(arena, &.{ root, ".git" });
        const checkout = if (Io.Dir.cwd().access(io, git, .{})) |_| true else |_| false;
        if (checkout) break;
        root = std.fs.path.dirname(root) orelse return &.{};
    } else return &.{};
    var found: std.ArrayList([]const u8) = .empty;
    var queue: std.ArrayList([]const u8) = .empty;
    try queue.append(arena, root);
    var seen: u32 = 0;
    var next: usize = 0;
    while (next < queue.items.len and found.items.len < SAME_NAME_SHOWN_MAX and
        seen < SAME_NAME_ENTRIES_MAX) : (next += 1)
    {
        var dir = Io.Dir.cwd().openDir(io, queue.items[next], .{ .iterate = true }) catch
            continue;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |entry| {
            seen += 1;
            if (std.mem.startsWith(u8, entry.name, ".")) continue;
            if (std.mem.eql(u8, entry.name, "build")) continue;
            const path = try std.fs.path.join(arena, &.{ queue.items[next], entry.name });
            if (!try files.guess_admits(arena, context, path)) continue;
            const folder_entry = entry.kind == .directory;
            if (std.mem.eql(u8, entry.name, name) and found.items.len < SAME_NAME_SHOWN_MAX) {
                const whole = if (folder_entry)
                    try std.mem.concat(arena, u8, &.{ path, "/" })
                else
                    path;
                try found.append(arena, try shown_path(arena, context, root, whole));
            }
            if (folder_entry) try queue.append(arena, path);
        }
    }
    return found.items;
}

fn name_less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// A name without its last extension, in lower case. The last dot starts the extension also
/// at the first byte: ".odin" has an empty stem.
fn stem_lower(arena: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    const base = std.fs.path.basename(name);
    const stem = if (std.mem.findScalarLast(u8, base, '.')) |dot| base[0..dot] else base;
    return std.ascii.allocLowerString(arena, stem);
}

/// How close the stem `s` of an entry is to the missing stem `w`, lower is closer; null when it
/// is neither a near spelling nor shares a topic word (four letters of a `_` or `-` word).
fn closeness(arena: std.mem.Allocator, s: []const u8, w: []const u8) error{OutOfMemory}!?u32 {
    var distance: u32 = if (s.len <= NAME_BYTES_MAX and w.len <= NAME_BYTES_MAX)
        edit_distance(s, w)
    else
        std.math.maxInt(u16);
    if (w.len >= 3 and (std.mem.find(u8, s, w) != null or (std.mem.find(u8, w, s) != null and
        s.len >= 3))) distance = @min(distance, 1);
    // A renamed package keeps its head: projectdb for project_db.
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
    // A guess usually names the topic right: "app_planner" finds app_plan_popup,
    // and "str_lib" finds "lib_string" by matching 3+ byte `_`/`-` tokens against `s` tokens.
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

fn bare(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(arena, s.len);
    for (s) |c| {
        if (c != '_' and c != '-') out.appendAssumeCapacity(c);
    }
    return out.items;
}

/// The edit distance of `s` and `t` in bytes; both are at most NAME_BYTES_MAX long.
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

const testing = std.testing;

test "missing: the word of an open failure" {
    try testing.expectEqualStrings("Not_Exist", word(error.FileNotFound));
    try testing.expectEqualStrings("Permission_Denied", word(error.AccessDenied));
    try testing.expectEqualStrings("ENOTDIR", word(error.NotDir));
}

test "missing: a near spelling, a topic word and a far name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(@as(?u32, 1), try closeness(arena, "parser", "parsr"));
    try testing.expectEqual(@as(?u32, 0), try closeness(arena, "projectdb", "project_db"));
    try testing.expect((try closeness(arena, "app_plan_popup", "app_planner")).? <= 2);
    try testing.expect((try closeness(arena, "planner_popup", "app_planx_window")).? >= TOPIC_RANK);
    try testing.expectEqual(@as(?u32, null), try closeness(arena, "a", "none"));
}

test "missing: 3-byte token prefixes match swapped compounds like str_lib -> lib_string" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hit_lib_string = try closeness(arena, "lib_string", "str_lib");
    try testing.expect(hit_lib_string != null);
    try testing.expect(try closeness(arena, "recent_text", "text_meta") != null);
}

test "missing: a name that starts with a dot has an empty stem; short names are close to it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("", try stem_lower(arena, ".odin"));
    try testing.expectEqualStrings("a", try stem_lower(arena, "a.lua"));
    try testing.expectEqualStrings("go", try stem_lower(arena, "go"));
    try testing.expectEqualStrings("x.tar", try stem_lower(arena, "X.tar.gz"));
    const wanted = try stem_lower(arena, ".odin");
    try testing.expectEqual(@as(?u32, 1), try closeness(arena, "a", wanted));
    try testing.expectEqual(@as(?u32, 2), try closeness(arena, "go", wanted));
    try testing.expectEqual(@as(?u32, null), try closeness(arena, "bin", wanted));
}

test "missing: a same-name path is shown without an absolute prefix" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The working folder is a part of the checkout; the home holds a package store.
    const context: files.Context = .{
        .io = testing.io,
        .root = "/work/checkout/server",
        .home = "/accounts/dev",
    };
    const checkout = "/work/checkout";
    try testing.expectEqualStrings(
        "src/a.zig",
        try shown_path(arena, &context, checkout, "/work/checkout/server/src/a.zig"),
    );
    try testing.expectEqualStrings(
        "src/vcs/",
        try shown_path(arena, &context, checkout, "/work/checkout/server/src/vcs/"),
    );
    // Outside the working folder: the checkout part only.
    try testing.expectEqualStrings(
        "ui/tui/a.zig",
        try shown_path(arena, &context, checkout, "/work/checkout/ui/tui/a.zig"),
    );
    // Under the home (a package store such as `.zig-pkg`): `~`, never the user's folder.
    try testing.expectEqualStrings(
        "~/.zig-pkg/demo_pkg/src/a.zig",
        try shown_path(
            arena,
            &context,
            "/accounts/dev/.zig-pkg/demo_pkg",
            "/accounts/dev/.zig-pkg/demo_pkg/src/a.zig",
        ),
    );
    // No home is known: the part below the checkout.
    const bare_context: files.Context = .{ .io = testing.io, .root = "/work/checkout/server" };
    const stored = try shown_path(
        arena,
        &bare_context,
        "/accounts/dev/.zig-pkg/demo_pkg",
        "/accounts/dev/.zig-pkg/demo_pkg/src/a.zig",
    );
    try testing.expectEqualStrings("src/a.zig", stored);
    // A library root of the call shows its name.
    const library_context: files.Context = .{
        .io = testing.io,
        .root = "/work/checkout/server",
        .library_root = "/accounts/dev/.zig-pkg/demo_pkg",
        .library_name = "demo_pkg",
    };
    const named = try shown_path(
        arena,
        &library_context,
        "/accounts/dev/.zig-pkg/demo_pkg",
        "/accounts/dev/.zig-pkg/demo_pkg/src/a.zig",
    );
    try testing.expectEqualStrings("demo_pkg:src/a.zig", named);
    for ([_][]const u8{ stored, named }) |text| {
        try testing.expect(!std.fs.path.isAbsolute(text));
        try testing.expectEqual(null, std.mem.find(u8, text, "accounts"));
    }
}

test "missing: large non-root nearest folder names path= in its query hint" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "server/src");
    var name_buf: [32]u8 = undefined;
    for (0..LISTED_MAX + 3) |i| {
        const sub = std.fmt.bufPrint(&name_buf, "server/src/f_{d:0>2}.zig", .{i}) catch unreachable;
        try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = "" });
    }
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const target = try std.fs.path.join(arena, &.{ root, "server/src/peer" });
    const ctx: files.Context = .{ .io = io, .root = root };
    const text = try hint(arena, &ctx, target);
    try testing.expect(std.mem.find(
        u8,
        text,
        "Nearest folder that exists: server/src (",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        text,
        "files{path=\"server/src\", depth=1} lists them",
    ) != null);
}
