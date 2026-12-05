//! The verification table: what a lane runs to prove a change, by area of the tree.
//!
//!   verify_table        every area
//!   verify_table BASE   the areas that `git diff BASE...HEAD` touches
//!
//! Each row comes from the tree, so it cannot go stale: the test steps are what
//! tools/test_impact.zig selects for the area's folder, and the filters are the name prefixes of
//! the tests in its files. A contract is a test that compares model-visible bytes with a stored
//! text; a change to a server area can break it from another folder, so the area lists it.
//! Exit 0; 1 when a contract filter matches no test (a renamed test left a dead filter); 2 on a
//! usage error.
const std = @import("std");
const impact = @import("test_impact.zig");

const Contract = enum { model_request, codemode_script };
const Contracts = std.EnumSet(Contract);

const CONTRACT_FILTERS = std.enums.EnumArray(Contract, []const u8).init(.{
    .model_request = "bench request: ",
    .codemode_script = "the recorded scripts give the recorded text and calls",
});

/// Tool texts, hints and refusals of these areas are part of the model request.
const SERVER_TEXT: Contracts = .initMany(&.{ .model_request, .codemode_script });

const Area = struct {
    name: []const u8,
    folder: []const u8,
    contracts: Contracts = .empty,
};

const AREAS = [_]Area{
    .{ .name = "server codemode", .folder = "server/src/codemode", .contracts = SERVER_TEXT },
    .{ .name = "harness", .folder = "server/src/harness", .contracts = SERVER_TEXT },
    .{ .name = "workers", .folder = "server/src/workers", .contracts = SERVER_TEXT },
    .{ .name = "runner text", .folder = "server/src/runner", .contracts = SERVER_TEXT },
    .{ .name = "policy", .folder = "server/src/policy" },
    .{ .name = "sandbox", .folder = "server/src/sandbox" },
    .{ .name = "wire", .folder = "server/src/wire" },
    .{ .name = "ui/ymui kit", .folder = "ui/ymui" },
    .{ .name = "ui/app", .folder = "ui/app" },
    .{ .name = "gui", .folder = "ui/gui" },
    .{ .name = "build/tools", .folder = "tools" },
};

const SOURCE_BYTES_MAX = 16 * 1024 * 1024;
const ENTRY_COUNT_MAX = 100_000;
const NAMES_BYTES_MAX = 1_000_000;
const GIT_SECONDS_MAX = 120;
/// A prefix is the text before the first colon of a test name, when it is this short.
const PREFIX_BYTES_MAX = 40;
const FILTERS_SHOWN = 8;

const Prefix = struct {
    name: []const u8,
    count: u32,

    fn before(_: void, a: Prefix, b: Prefix) bool {
        if (a.count != b.count) return a.count > b.count;
        return std.mem.order(u8, a.name, b.name) == .lt;
    }
};

const Scan = struct {
    tests: u32 = 0,
    prefixes: std.StringHashMapUnmanaged(u32) = .empty,
};

/// The name of the test that a source line declares.
fn test_name(line: []const u8) ?[]const u8 {
    const open = "test \"";
    if (!std.mem.startsWith(u8, line, open)) return null;
    const rest = line[open.len..];
    const end = std.mem.findLast(u8, rest, "\"") orelse return null;
    return rest[0..end];
}

fn name_prefix(name: []const u8) ?[]const u8 {
    const at = std.mem.findScalar(u8, name, ':') orelse return null;
    if (at == 0 or at > PREFIX_BYTES_MAX) return null;
    return name[0..at];
}

/// True when a changed path (a NUL-separated list) is inside the folder.
fn touches(names: []const u8, folder: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, names, 0);
    while (it.next()) |name| {
        if (name.len > folder.len and name[folder.len] == '/' and
            std.mem.startsWith(u8, name, folder)) return true;
    }
    return false;
}

fn scan_area(init: std.process.Init, folder: []const u8, found: *Contracts) !Scan {
    const arena = init.arena.allocator();
    var scan: Scan = .{};
    var dir = try std.Io.Dir.cwd().openDir(init.io, folder, .{ .iterate = true });
    defer dir.close(init.io);
    var walk = try dir.walk(init.gpa);
    defer walk.deinit();
    for (0..ENTRY_COUNT_MAX) |_| {
        const entry = try walk.next(init.io) orelse break;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try entry.dir.readFileAlloc(
            init.io,
            entry.basename,
            init.gpa,
            .limited(SOURCE_BYTES_MAX),
        );
        defer init.gpa.free(source);
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            const name = test_name(line) orelse continue;
            scan.tests += 1;
            for (std.enums.values(Contract)) |contract| {
                if (std.mem.find(u8, name, CONTRACT_FILTERS.get(contract)) != null) {
                    found.insert(contract);
                }
            }
            const prefix = name_prefix(name) orelse continue;
            const slot = try scan.prefixes.getOrPut(arena, prefix);
            if (!slot.found_existing) {
                slot.key_ptr.* = try arena.dupe(u8, prefix);
                slot.value_ptr.* = 0;
            }
            slot.value_ptr.* += 1;
        }
    } else return error.TooManyEntries;
    return scan;
}

fn write_area(init: std.process.Init, out: *std.Io.Writer, area: Area, scan: Scan) !void {
    const arena = init.arena.allocator();
    const roots = impact.path_roots(try arena.print("{s}/", .{area.folder}));
    try out.print("## {s}: {s} ({d} tests)\n", .{ area.name, area.folder, scan.tests });
    const ui = roots.contains(.gui) or roots.contains(.app) or roots.contains(.ymui);
    try out.print("check:     zig build check{s}\n", .{if (ui) " -Dgui" else ""});
    try out.writeAll("steps:    ");
    var root_it = roots.iterator();
    while (root_it.next()) |root| try out.print(" zig build test_{t};", .{root});
    try out.writeAll("\nfilters:  ");
    var prefixes: std.ArrayList(Prefix) = .empty;
    var it = scan.prefixes.iterator();
    while (it.next()) |entry| {
        try prefixes.append(arena, .{ .name = entry.key_ptr.*, .count = entry.value_ptr.* });
    }
    std.mem.sort(Prefix, prefixes.items, {}, Prefix.before);
    const shown = prefixes.items[0..@min(prefixes.items.len, FILTERS_SHOWN)];
    for (shown) |prefix| try out.print(" -Dfilter=\"{s}\" ({d});", .{ prefix.name, prefix.count });
    try out.writeAll("\n");
    if (area.contracts.count() != 0) {
        try out.writeAll("contracts: zig build test");
        var contract_it = area.contracts.iterator();
        while (contract_it.next()) |contract| {
            try out.print(" -Dfilter=\"{s}\"", .{CONTRACT_FILTERS.get(contract)});
        }
        try out.writeAll("\n");
    }
    try out.writeAll("\n");
}

fn changed_names(init: std.process.Init, base: []const u8) ![]u8 {
    const range = try init.arena.allocator().print("{s}...HEAD", .{base});
    const result = try std.process.run(init.gpa, init.io, .{
        .argv = &.{ "git", "diff", "--no-renames", "--name-only", "-z", range, "--" },
        .stdout_limit = .limited(NAMES_BYTES_MAX),
        .stderr_limit = .limited(64 * 1024),
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(GIT_SECONDS_MAX) } },
    });
    defer init.gpa.free(result.stderr);
    errdefer init.gpa.free(result.stdout);
    const ok = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        std.log.err("git diff {s}: {s}", .{ range, std.mem.trimEnd(u8, result.stderr, "\r\n") });
        return error.GitFailed;
    }
    return result.stdout;
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("verify_table: {t}", .{err});
        return 2;
    };
}

fn run(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const base: ?[]const u8 = switch (args.len) {
        1 => null,
        2 => args[1],
        else => "",
    };
    if (base) |ref| if (ref.len == 0 or ref[0] == '-') {
        std.log.err("usage: verify_table [BASE]", .{});
        return 2;
    };
    const names: ?[]u8 = if (base) |ref| try changed_names(init, ref) else null;
    defer if (names) |list| init.gpa.free(list);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;
    var found: Contracts = .empty;
    for (AREAS) |area| {
        const scan = try scan_area(init, area.folder, &found);
        if (names) |list| if (!touches(list, area.folder)) continue;
        try write_area(init, out, area, scan);
    }
    if (names) |list| {
        const roots = try impact.from_diff(list);
        try out.print("## lane {s}...HEAD\nsteps:    ", .{base.?});
        var it = roots.iterator();
        while (it.next()) |root| try out.print(" zig build test_{t};", .{root});
        try out.print("\nor:        zig build test_impact -Dbase={s}\n", .{base.?});
    }
    var failed = false;
    for (std.enums.values(Contract)) |contract| {
        if (found.contains(contract)) continue;
        try out.print("FAIL no test matches the contract filter \"{s}\"\n", .{
            CONTRACT_FILTERS.get(contract),
        });
        failed = true;
    }
    try out.flush();
    return @intFromBool(failed);
}

test "verify table: a test line gives its name and its prefix" {
    const name = test_name("test \"codemode helpers: steps stop on a failure\" {").?;
    try std.testing.expectEqualStrings("codemode helpers: steps stop on a failure", name);
    try std.testing.expectEqualStrings("codemode helpers", name_prefix(name).?);
}

test "verify table: a line that declares no test gives no name" {
    try std.testing.expectEqual(null, test_name("    try expect(test_name(\"x\") == null);"));
    try std.testing.expectEqual(null, test_name("test {"));
}

test "verify table: a name with no colon or a long first part has no prefix" {
    try std.testing.expectEqual(null, name_prefix("a plain name"));
    try std.testing.expectEqual(null, name_prefix(": starts with a colon"));
    const long: [PREFIX_BYTES_MAX + 1]u8 = @splat('a');
    try std.testing.expectEqual(null, name_prefix(long ++ ": x"));
}

test "verify table: a changed path touches its folder and not a sibling folder" {
    const names = "docs/a.md\x00server/src/runner/process.zig\x00";
    try std.testing.expect(touches(names, "server/src/runner"));
    try std.testing.expect(!touches("server/src/runner2/a.zig\x00", "server/src/runner"));
    try std.testing.expect(!touches("server/src/runner\x00", "server/src/runner"));
}

test "verify table: each area folder selects the steps of test_impact" {
    for (AREAS) |area| {
        var buffer: [128]u8 = undefined;
        const path = try std.mem.print(&buffer, "{s}/", .{area.folder});
        try std.testing.expect(impact.path_roots(path).count() != 0);
    }
    try std.testing.expectEqual(
        impact.Roots.initOne(.server),
        impact.path_roots("server/src/runner/"),
    );
    try std.testing.expectEqual(
        impact.Roots.initMany(&.{ .ymui, .app, .gui }),
        impact.path_roots("ui/ymui/"),
    );
}
