//! Parser, validator, and longest-prefix diff classifier for `docs/architecture/primitives.zon`.
//!
//! Run directly (`zig build primitives_classify -- <path>...`) to classify changed paths, or
//! through `zig build doc_check` (and `zig build gate`) to enforce map integrity.
const std = @import("std");
const common = @import("common.zig");
const Io = std.Io;

pub const DEFAULT_MAP_PATH = "docs/architecture/primitives.zon";
pub const SUMMARY_BYTES_MAX = 120;
pub const MAP_VERSION: u32 = 1;
const COVERED_ROOTS = [_][]const u8{ "server/src", "ui" };

pub const GroupId = enum {
    server_core,
    server_exec,
    server_coord,
    ui_shared,
    ui_frontends,
    tooling,
};

pub const ReviewPolicy = enum {
    none,
    policy,
};

pub const Skill = enum {
    none,
    zig_lang,
    ymir_ui,
    titan,
};

pub const Group = struct {
    id: GroupId,
    name: []const u8,
};

pub const Primitive = struct {
    id: []const u8,
    group: GroupId,
    name: []const u8,
    summary: []const u8,
    review: ReviewPolicy = .none,
    skill: Skill = .none,
    test_filter: []const u8 = "",
    code: []const []const u8,
    docs: []const []const u8 = &.{},
    decisions: []const []const u8 = &.{},
};

pub const Invariant = struct {
    id: []const u8,
    summary: []const u8,
    code: []const []const u8 = &.{},
    docs: []const []const u8 = &.{},
};

pub const Map = struct {
    version: u32,
    groups: []const Group,
    primitives: []const Primitive,
    invariants: []const Invariant,
};

pub const ParseResult = union(enum) {
    ok: Map,
    failed: []const u8,
};

pub const Classification = struct {
    primitives: []const *const Primitive,
    unmatched: []const []const u8,
    needs_policy_review: bool,
    needs_ui_skill: bool,
};

pub fn parse(arena: std.mem.Allocator, source: []const u8) error{OutOfMemory}!ParseResult {
    const source_z = try arena.dupeSentinel(u8, source, 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(Map, .{
        .gpa = arena,
        .arena = arena,
        .source = source_z,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            const msg = try std.fmt.allocPrint(arena, "{f}", .{diagnostics.fmt(DEFAULT_MAP_PATH)});
            return .{ .failed = msg };
        },
    };
    return .{ .ok = parsed };
}

pub const ValidateOptions = struct {
    check_paths: bool = true,
    check_root_coverage: bool = true,
};

pub fn validate(
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    map: Map,
    options: ValidateOptions,
) error{OutOfMemory}![][]const u8 {
    var errors: std.ArrayList([]const u8) = .empty;
    if (map.version != MAP_VERSION) {
        try errors.append(arena, try std.fmt.allocPrint(
            arena,
            "version must be {d}, got {d}",
            .{ MAP_VERSION, map.version },
        ));
    }

    var group_seen: std.EnumSet(GroupId) = .empty;
    for (map.groups) |g| {
        if (group_seen.contains(g.id)) {
            try errors.append(arena, try std.fmt.allocPrint(
                arena,
                "duplicate group id: {s}",
                .{@tagName(g.id)},
            ));
        }
        group_seen.insert(g.id);
        if (std.mem.trim(u8, g.name, " \t").len == 0) {
            try errors.append(arena, try std.fmt.allocPrint(
                arena,
                "group {s}: empty name",
                .{@tagName(g.id)},
            ));
        }
    }

    var prim_ids: std.StringHashMapUnmanaged(void) = .empty;
    var code_roots: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (map.primitives) |p| {
        if (p.id.len == 0) {
            try errors.append(arena, "primitive has empty id");
            continue;
        }
        if ((try prim_ids.getOrPut(arena, p.id)).found_existing) {
            try errors.append(arena, try std.fmt.allocPrint(
                arena,
                "duplicate primitive id: {s}",
                .{p.id},
            ));
        }
        if (!group_seen.contains(p.group)) {
            try errors.append(arena, try std.fmt.allocPrint(
                arena,
                "primitive {s}: undeclared group {s}",
                .{ p.id, @tagName(p.group) },
            ));
        }
        if (std.mem.trim(u8, p.name, " \t").len == 0) {
            try errors.append(arena, try std.fmt.allocPrint(
                arena,
                "primitive {s}: empty name",
                .{p.id},
            ));
        }
        try check_summary(arena, &errors, "primitive", p.id, p.summary);
        if (p.code.len == 0) {
            try errors.append(arena, try std.fmt.allocPrint(
                arena,
                "primitive {s}: code list is empty",
                .{p.id},
            ));
        }
        for (p.code) |path| {
            const dup = try code_roots.getOrPut(arena, path);
            if (dup.found_existing) {
                try errors.append(arena, try std.fmt.allocPrint(
                    arena,
                    "code root {s} listed by both {s} and {s}",
                    .{ path, dup.value_ptr.*, p.id },
                ));
            } else {
                dup.value_ptr.* = p.id;
            }
            if (options.check_paths) {
                try check_path(arena, io, dir, &errors, "primitive", p.id, "code", path);
            }
        }
        if (options.check_paths) {
            for (p.docs) |path| {
                try check_path(arena, io, dir, &errors, "primitive", p.id, "docs", path);
            }
            for (p.decisions) |path| {
                try check_path(arena, io, dir, &errors, "primitive", p.id, "decisions", path);
            }
        }
    }

    var inv_ids: std.StringHashMapUnmanaged(void) = .empty;
    for (map.invariants) |inv| {
        if (inv.id.len == 0) {
            try errors.append(arena, "invariant has empty id");
            continue;
        }
        if ((try inv_ids.getOrPut(arena, inv.id)).found_existing) {
            try errors.append(arena, try std.fmt.allocPrint(
                arena,
                "duplicate invariant id: {s}",
                .{inv.id},
            ));
        }
        try check_summary(arena, &errors, "invariant", inv.id, inv.summary);
        if (options.check_paths) {
            for (inv.code) |path| {
                try check_path(arena, io, dir, &errors, "invariant", inv.id, "code", path);
            }
            for (inv.docs) |path| {
                try check_path(arena, io, dir, &errors, "invariant", inv.id, "docs", path);
            }
        }
    }

    if (options.check_paths and options.check_root_coverage) {
        for (COVERED_ROOTS) |root| {
            try check_subdir_coverage(arena, io, dir, map, root, &errors);
        }
    }

    return errors.toOwnedSlice(arena);
}

fn check_summary(
    arena: std.mem.Allocator,
    errors: *std.ArrayList([]const u8),
    kind: []const u8,
    id: []const u8,
    summary: []const u8,
) error{OutOfMemory}!void {
    const trimmed = std.mem.trim(u8, summary, " \t");
    if (trimmed.len == 0) {
        try errors.append(arena, try std.fmt.allocPrint(
            arena,
            "{s} {s}: empty summary",
            .{ kind, id },
        ));
        return;
    }
    if (std.mem.findAny(u8, summary, "\r\n") != null) {
        try errors.append(arena, try std.fmt.allocPrint(
            arena,
            "{s} {s}: summary must be a single line",
            .{ kind, id },
        ));
    }
    if (summary.len > SUMMARY_BYTES_MAX) {
        try errors.append(arena, try std.fmt.allocPrint(
            arena,
            "{s} {s}: summary is {d} bytes (max {d}); move detail to docs",
            .{ kind, id, summary.len, SUMMARY_BYTES_MAX },
        ));
    }
}

fn check_path(
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    errors: *std.ArrayList([]const u8),
    kind: []const u8,
    id: []const u8,
    field: []const u8,
    raw_path: []const u8,
) error{OutOfMemory}!void {
    if (raw_path.len == 0 or raw_path[0] == '/') {
        try errors.append(arena, try std.fmt.allocPrint(
            arena,
            "{s} {s}: {s} path must be repo-relative: {s}",
            .{ kind, id, field, raw_path },
        ));
        return;
    }
    const is_dir = raw_path[raw_path.len - 1] == '/';
    const trimmed = if (is_dir) raw_path[0 .. raw_path.len - 1] else raw_path;
    const stat = dir.statFile(io, trimmed, .{}) catch {
        try errors.append(arena, try std.fmt.allocPrint(
            arena,
            "{s} {s}: {s} path does not exist: {s}",
            .{ kind, id, field, raw_path },
        ));
        return;
    };
    if (is_dir and stat.kind != .directory) {
        try errors.append(arena, try std.fmt.allocPrint(
            arena,
            "{s} {s}: {s} trailing '/' expects a directory: {s}",
            .{ kind, id, field, raw_path },
        ));
    } else if (!is_dir and stat.kind == .directory) {
        try errors.append(arena, try std.fmt.allocPrint(
            arena,
            "{s} {s}: {s} directory path needs a trailing '/': {s}",
            .{ kind, id, field, raw_path },
        ));
    }
}

fn check_subdir_coverage(
    arena: std.mem.Allocator,
    io: Io,
    dir: Io.Dir,
    map: Map,
    root: []const u8,
    errors: *std.ArrayList([]const u8),
) error{OutOfMemory}!void {
    var sub = dir.openDir(io, root, .{ .iterate = true }) catch {
        try errors.append(arena, try std.fmt.allocPrint(
            arena,
            "covered root folder missing: {s}",
            .{root},
        ));
        return;
    };
    defer sub.close(io);
    var it = sub.iterate();
    for (0..common.LIST_MAX) |_| {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.kind != .directory) continue;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const probe = try std.fmt.allocPrint(arena, "{s}/{s}/probe.zig", .{ root, entry.name });
        if (classify_path(map, probe) == null) {
            try errors.append(arena, try std.fmt.allocPrint(
                arena,
                "uncovered folder {s}/{s}/ (add it to {s})",
                .{ root, entry.name, DEFAULT_MAP_PATH },
            ));
        }
    }
}

/// Returns the owning primitive for `rel_path` via longest-prefix match, or null when unmapped.
pub fn classify_path(map: Map, rel_path: []const u8) ?*const Primitive {
    const clean = std.mem.trimStart(u8, rel_path, "./");
    var best: ?*const Primitive = null;
    var best_len: usize = 0;
    for (map.primitives) |*prim| {
        for (prim.code) |root| {
            if (!matches_root(clean, root)) continue;
            if (root.len > best_len) {
                best = prim;
                best_len = root.len;
            }
        }
    }
    return best;
}

fn matches_root(path: []const u8, root: []const u8) bool {
    if (root.len == 0) return false;
    if (root[root.len - 1] == '/') {
        const prefix = root[0 .. root.len - 1];
        return std.mem.startsWith(u8, path, root) or std.mem.eql(u8, path, prefix);
    }
    return std.mem.eql(u8, path, root);
}

pub fn classify_paths(
    arena: std.mem.Allocator,
    map: Map,
    paths: []const []const u8,
) error{OutOfMemory}!Classification {
    var matched: std.ArrayList(*const Primitive) = .empty;
    var unmatched: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var needs_policy = false;
    var needs_ui = false;

    for (paths) |p| {
        if (classify_path(map, p)) |prim| {
            if (!(try seen.getOrPut(arena, prim.id)).found_existing) {
                try matched.append(arena, prim);
            }
            if (prim.review == .policy) needs_policy = true;
            switch (prim.skill) {
                .ymir_ui, .titan => needs_ui = true,
                .none, .zig_lang => {},
            }
        } else {
            try unmatched.append(arena, p);
        }
    }
    return .{
        .primitives = try matched.toOwnedSlice(arena),
        .unmatched = try unmatched.toOwnedSlice(arena),
        .needs_policy_review = needs_policy,
        .needs_ui_skill = needs_ui,
    };
}

/// Validates `path` (default `DEFAULT_MAP_PATH`) and reports failures through `output`.
pub fn check_file(
    arena: std.mem.Allocator,
    io: Io,
    output: common.Output,
    path: []const u8,
) !u32 {
    const data = switch (try common.read_file(arena, io, .cwd(), path)) {
        .ok => |bytes| bytes,
        .failed => |why| {
            try output.print("FAIL {s}:1: {s}\n", .{ path, why });
            return 1;
        },
    };
    const map = switch (try parse(arena, data)) {
        .ok => |m| m,
        .failed => |why| {
            try output.print("FAIL {s}:1: parse error: {s}\n", .{ path, why });
            return 1;
        },
    };
    const errors = try validate(arena, io, .cwd(), map, .{});
    for (errors) |msg| {
        try output.print("FAIL {s}:1: {s}\n", .{ path, msg });
    }
    return @intCast(errors.len);
}

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const data = switch (try common.read_file(arena, io, .cwd(), DEFAULT_MAP_PATH)) {
        .ok => |bytes| bytes,
        .failed => |why| {
            try output.print_err("primitives: {s}: {s}\n", .{ DEFAULT_MAP_PATH, why });
            return 1;
        },
    };
    const map = switch (try parse(arena, data)) {
        .ok => |m| m,
        .failed => |why| {
            try output.print_err("primitives: parse failed: {s}\n", .{why});
            return 1;
        },
    };
    if (args.len <= 1 or std.mem.eql(u8, args[1], "--check")) {
        const errors = try validate(arena, io, .cwd(), map, .{});
        for (errors) |msg| try output.print("FAIL {s}: {s}\n", .{ DEFAULT_MAP_PATH, msg });
        if (errors.len > 0) return 1;
        try output.print("primitives: ok ({d} primitives, {d} invariants)\n", .{
            map.primitives.len,
            map.invariants.len,
        });
        return 0;
    }

    const res = try classify_paths(arena, map, args[1..]);
    for (res.primitives) |prim| {
        try output.print("primitive {s} ({s}, review={s}, skill={s}, filter={s})\n", .{
            prim.id,
            @tagName(prim.group),
            @tagName(prim.review),
            @tagName(prim.skill),
            prim.test_filter,
        });
    }
    for (res.unmatched) |p| try output.print("unmatched {s}\n", .{p});
    try output.print("traits: policy_review={s} ui_skill={s}\n", .{
        if (res.needs_policy_review) "yes" else "no",
        if (res.needs_ui_skill) "yes" else "no",
    });
    return 0;
}

const testing = std.testing;

test "primitives: repo map parses, resolves every path, and covers server/src and ui" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const data = switch (try common.read_file(arena, io, .cwd(), DEFAULT_MAP_PATH)) {
        .ok => |bytes| bytes,
        .failed => |why| {
            std.debug.print("failed to read {s}: {s}\n", .{ DEFAULT_MAP_PATH, why });
            return error.ReadFailed;
        },
    };
    const map = switch (try parse(arena, data)) {
        .ok => |m| m,
        .failed => |why| {
            std.debug.print("parse error: {s}\n", .{why});
            return error.ParseFailed;
        },
    };
    const errors = try validate(arena, io, .cwd(), map, .{});
    if (errors.len > 0) {
        for (errors) |e| std.debug.print("validation error: {s}\n", .{e});
        return error.ValidationFailed;
    }
    try testing.expect(map.primitives.len >= 20);
    try testing.expect(map.invariants.len >= 5);
}

test "primitives: validator catches duplicate id, long summary, missing path, and bad version" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bad_zon =
        \\.{
        \\    .version = 2,
        \\    .groups = .{
        \\        .{ .id = .server_core, .name = "Core" },
        \\    },
        \\    .primitives = .{
        \\        .{
        \\            .id = "dup",
        \\            .group = .server_core,
        \\            .name = "First",
        \\            .summary = "Line one\nline two",
        \\            .code = .{ "does/not/exist/" },
        \\        },
        \\        .{
        \\            .id = "dup",
        \\            .group = .server_core,
        \\            .name = "Second",
    ++ "\n            .summary = \"" ++
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" ++
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" ++
        "\",\n" ++
        \\            .code = .{ "build.zig" },
        \\        },
        \\    },
        \\    .invariants = .{},
        \\}
    ;
    const map = switch (try parse(arena, bad_zon)) {
        .ok => |m| m,
        .failed => return error.UnexpectedParseFailure,
    };
    const errors = try validate(arena, testing.io, .cwd(), map, .{
        .check_paths = true,
        .check_root_coverage = false,
    });
    var saw_version = false;
    var saw_dup = false;
    var saw_newline = false;
    var saw_long = false;
    var saw_missing = false;
    for (errors) |e| {
        if (std.mem.find(u8, e, "version must be 1") != null) saw_version = true;
        if (std.mem.find(u8, e, "duplicate primitive id: dup") != null) saw_dup = true;
        if (std.mem.find(u8, e, "single line") != null) saw_newline = true;
        if (std.mem.find(u8, e, "max 120") != null) saw_long = true;
        if (std.mem.find(u8, e, "does not exist: does/not/exist/") != null) saw_missing = true;
    }
    try testing.expect(saw_version);
    try testing.expect(saw_dup);
    try testing.expect(saw_newline);
    try testing.expect(saw_long);
    try testing.expect(saw_missing);
}

test "primitives: classify_path picks longest prefix and propagates policy and ui traits" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const data = switch (try common.read_file(arena, testing.io, .cwd(), DEFAULT_MAP_PATH)) {
        .ok => |bytes| bytes,
        .failed => return error.ReadFailed,
    };
    const map = switch (try parse(arena, data)) {
        .ok => |m| m,
        .failed => return error.ParseFailed,
    };

    // Longest-prefix: tools/gate/doc_check.zig matches build_gate (tools/gate/),
    // not tools_benches (tools/).
    const gate_prim = classify_path(map, "tools/gate/doc_check.zig") orelse return error.Missing;
    try testing.expectEqualStrings("build_gate", gate_prim.id);

    const bench_prim = classify_path(map, "tools/diff_lint.zig") orelse return error.Missing;
    try testing.expectEqualStrings("tools_benches", bench_prim.id);

    const cls = try classify_paths(arena, map, &.{
        "server/src/policy/check.zig",
        "ui/tui/screen.zig",
        "README.md",
    });
    try testing.expectEqual(@as(usize, 2), cls.primitives.len);
    try testing.expectEqual(@as(usize, 1), cls.unmatched.len);
    try testing.expectEqualStrings("README.md", cls.unmatched[0]);
    try testing.expect(cls.needs_policy_review);
    try testing.expect(!cls.needs_ui_skill);
}
