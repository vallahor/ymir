//! Pinned scan fixtures over the disk tree and the scout receiver.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const scout_tool = @import("tool.zig");
const tree = @import("tree.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const Store = @import("store.zig");
const contains = struct {
    fn text(haystack: []const u8, needle: []const u8) bool {
        return std.mem.find(u8, haystack, needle) != null;
    }
}.text;

const Fixture = struct {
    tmp: testing.TmpDir,
    memory: std.heap.ArenaAllocator,
    disk: tree.DiskTree,
    finder: TreeFinder,

    fn init(f: *Fixture) void {
        f.tmp = testing.tmpDir(.{});
        f.memory = .init(testing.allocator);
        f.disk = .{ .io = testing.io, .root = f.tmp.dir };
        f.finder = .{ .io = testing.io };
    }

    fn deinit(f: *Fixture) void {
        f.finder.deinit();
        f.memory.deinit();
        f.tmp.cleanup();
    }

    fn arena(f: *Fixture) Allocator {
        return f.memory.allocator();
    }

    fn put(f: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try f.tmp.dir.createDirPath(testing.io, dir);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    // reference: src/harness/scout_scan_words_test.odin:10
    fn files(f: *Fixture, inputs: []const [2][]const u8) !void {
        for (inputs) |entry| try f.put(entry[0], entry[1]);
    }

    fn scout(f: *Fixture) !scout_tool.Scout {
        var disk = f.disk.tree();
        disk.checkout = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.arena());
        return .{
            .io = testing.io,
            .tree = disk,
            .finder = f.finder.finder(),
            .store = null,
            .session = "",
        };
    }

    fn page(f: *Fixture, args: []const u8) !Page {
        var receiver = try f.scout();
        return scan_page(f.arena(), &receiver, args);
    }
};

const OUTPUT_BYTES_MAX = 12 * 1024;
const FILE_BYTES_MAX = 256 * 1024;
const Item = struct {
    path: []const u8,
    symbols: []const struct { name: []const u8 } = &.{},
    measured_files: u32 = 0,
    @"error": []const u8 = "",
};
const Page = struct {
    text: []const u8,
    counts: struct { files: u32, measured_files: u32 },
    retrieval: struct { io_bytes: u32 },
    items: []const Item,
};

// reference: src/harness/scout_scan_words_test.odin:15
fn scan_page(
    arena: Allocator,
    receiver: *scout_tool.Scout,
    args: []const u8,
) (std.json.ParseError(std.json.Scanner) || error{TestUnexpectedResult})!Page {
    const controls = @import("inventory_controls.zig");
    const inventory = @import("inventory_packet.zig");
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{});
    try testing.expect(value == .object);
    const options = switch (try controls.parse(arena, value)) {
        .ready => |options| options,
        .failure => |reason| {
            std.debug.print("scan {s}: {s}\n", .{ args, reason });
            return error.TestUnexpectedResult;
        },
    };
    const roots = try controls.entered_roots(arena, value);
    var source = receiver.tree;
    source.read_scope = receiver.read_scope orelse source.read_scope;
    const context: @import("followup.zig").Context = .{
        .io = receiver.io,
        .tree = source,
        .finder = receiver.finder,
        .bounds = receiver.bounds,
        .semantic = null,
        .store = null,
        .session = "",
        .library_roots = &.{},
    };
    if (try inventory.blocked(arena, source, roots)) |reason| {
        std.debug.print("scan {s}: {s}\n", .{ args, reason });
        return error.TestUnexpectedResult;
    }
    const result = switch (try inventory.make(arena, &context, value, roots, options, null, null)) {
        .ready => |ready| if (options.json) ready.encoded else ready.text,
        .failure => |reason| {
            std.debug.print("scan {s}: {s}\n", .{ args, reason });
            return error.TestUnexpectedResult;
        },
    };
    errdefer std.debug.print("scan {s}:\n{s}\n", .{ args, result });
    try testing.expect(result.len <= OUTPUT_BYTES_MAX);
    return std.json.parseFromSliceLeaky(Page, arena, result, .{ .ignore_unknown_fields = true });
}

// reference: src/harness/scout_scopes_test.odin:85
test "reference scout: truncated inventory cannot resume by offset" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.files(&.{ .{ "a", "data" }, .{ "b", "data" }, .{ "c", "data" } });
    const arena = fixture.arena();
    const scout = try fixture.scout();
    const root = scout.tree.checkout;
    const pins = [_]tree.Pin{.{ .prefix = root, .dir = fixture.tmp.dir }};
    fixture.disk.pins = &pins;
    const inventory = @import("inventory_external.zig");
    const args = try arena.print("{{\"path\":{f},\"limit\":1}}", .{std.json.fmt(root, .{})});
    var value = try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{});
    const options = @import("inventory_controls.zig");
    const parsed = try options.parse(arena, value);
    try testing.expect(parsed == .ready);
    const first = try inventory.page(
        arena,
        scout.tree,
        root,
        root,
        parsed.ready,
        2,
        inventory.BYTES_MAX,
    );
    try testing.expect(first == .page);
    try testing.expect(first.page.scan_partial);
    try testing.expect(!first.page.more);
    try testing.expect(contains(first.page.coverage, "omitted entries unknown"));
    try value.object.put(arena, "offset", .{ .integer = 1 });
    const retry = try options.parse(arena, value);
    try testing.expect(retry == .ready);
    const resumed = try inventory.page(
        arena,
        scout.tree,
        root,
        root,
        retry.ready,
        2,
        inventory.BYTES_MAX,
    );
    try testing.expect(resumed == .failure);
    try testing.expect(contains(resumed.failure, "cannot resume"));
}

fn repeat(arena: Allocator, byte: u8, len: usize) Allocator.Error![]const u8 {
    const bytes = try arena.alloc(u8, len);
    @memset(bytes, byte);
    return bytes;
}

// reference: src/harness/scout_scan_core_test.odin:88
test "reference scout: tree skips and unknown lines" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.files(&.{
        .{ ".git/config", "ignored" },
        .{ ".gitignore", "ignored/\n" },
        .{ "ignored/secret.py", "def hidden(): pass\n" },
        .{ "vendor/dependency.py", "def hidden(): pass\n" },
        .{ "build/generated.py", "def hidden(): pass\n" },
        .{ "src/a.py", "def visible():\n    pass\n" },
        .{ "binary.dat", "abc\x00def" },
        .{ "large.py", try repeat(f.arena(), 'x', FILE_BYTES_MAX + 1) },
    });
    const p = try f.page("{\"mode\":\"tree\",\"depth\":2,\"json\":true}");
    errdefer std.debug.print("tree:\n{s}\n", .{p.text});
    try testing.expectEqual(3, p.counts.files);
    try testing.expectEqual(1, p.counts.measured_files);
    try testing.expect(contains(p.text, "partial line coverage"));
    try testing.expect(contains(p.text, "contents not scanned"));
    for (p.items) |row| {
        try testing.expectEqual(0, row.symbols.len);
        try testing.expect(!contains(row.path, "secret.py"));
        try testing.expect(!contains(row.path, "dependency.py"));
        if (std.mem.eql(u8, row.path, "large.py") or std.mem.eql(u8, row.path, "binary.dat")) {
            try testing.expectEqual(0, row.measured_files);
            try testing.expect(row.@"error".len != 0);
        }
    }
}

const SOURCE_BYTES_MAX = 16 * 1024 * 1024;

fn fixture_scope(user: *anyopaque, _: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const root: *const []const u8 = @ptrCast(@alignCast(user));
    return if (tree.relative(root.*, path) != null) "" else "denied";
}

// reference: src/harness/scout_scan_io_test.odin:93
test "reference scout: ignore semantics and shared total IO" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.files(&.{
        .{ ".git/HEAD", "ref: refs/heads/main\n" },
        .{ ".git/info/exclude", "excluded.py\n" },
        .{ ".gitignore", "hidden.py\n" },
        .{ ".ignore", "other.py\n" },
        .{ ".rgignore", "rg.py\n" },
        .{ "hidden.py", "pass\n" },
        .{ "excluded.py", "pass\n" },
        .{ "other.py", "pass\n" },
        .{ "rg.py", "pass\n" },
        .{ "visible.py", "def visible(): pass\n" },
    });
    var receiver = try f.scout();
    receiver.read_scope = .{ .context = @ptrCast(&receiver.tree.checkout), .check = fixture_scope };
    receiver.bounds.source_bytes_max = SOURCE_BYTES_MAX;
    const request = "{\"json\":true}";
    const p = try scan_page(f.arena(), &receiver, request);
    const expected = "excluded.py\n".len + "hidden.py\n".len + "other.py\n".len +
        "rg.py\n".len + "def visible(): pass\n".len;
    errdefer std.debug.print("expected {d} IO bytes, got {d}\n{s}", .{
        expected, p.retrieval.io_bytes, p.text,
    });
    try testing.expectEqual(1, p.counts.files);
    try testing.expectEqual(expected, p.retrieval.io_bytes);
    receiver.bounds.source_bytes_max = expected - 1;
    const short = try scan_page(f.arena(), &receiver, request);
    try testing.expect(short.retrieval.io_bytes <= expected - 1);
    try testing.expectEqual(0, short.counts.measured_files);

    try f.tmp.dir.deleteFile(testing.io, ".git/HEAD");
    try f.tmp.dir.deleteFile(testing.io, ".git/info/exclude");
    try f.tmp.dir.deleteDir(testing.io, ".git/info");
    try f.tmp.dir.deleteDir(testing.io, ".git");
    try f.put(".git", "gitdir: control\n");
    try f.put("control/commondir", "../common\n");
    try f.put("common/info/exclude", "excluded.py\n");
    receiver.bounds.source_bytes_max = SOURCE_BYTES_MAX;
    const worktree = try scan_page(f.arena(), &receiver, request);
    errdefer std.debug.print("expected no excluded.py row, got:\n{s}", .{worktree.text});
    try testing.expect(worktree.retrieval.io_bytes <= SOURCE_BYTES_MAX);
    for (worktree.items) |row| {
        try testing.expect(!std.mem.eql(u8, "excluded.py", row.path));
    }
}

// reference: src/harness/explore_test.odin:189
// This is the direct scan (lines 203–208), not the public query or Kotlin cases.
test "reference scout: direct scan finds Go and Rust definitions" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.files(&.{
        .{ "cmd/main.go", "package main\n\nfunc run_search(q string) int {\n" ++
            "\treturn len(q)\n}\n\nfunc main() { run_search(\"x\") }\n" },
        .{ "src/lib.rs", "pub fn parse_flags(a: &str) -> usize {\n" ++
            "    a.len()\n}\n\nfn main() { parse_flags(\"x\"); }\n" },
        .{ "app/App.kt", "fun kotlin_only(): Int = 1\n" },
    });
    const cases = [_]struct { args: []const u8, name: []const u8 }{
        .{ .args = "{\"path\":\"cmd\",\"json\":true}", .name = "run_search" },
        .{ .args = "{\"path\":\"src\",\"json\":true}", .name = "parse_flags" },
    };
    for (cases) |case| {
        const page = try fixture.page(case.args);
        var found = false;
        for (page.items) |item| {
            for (item.symbols) |symbol| {
                if (std.mem.eql(u8, symbol.name, case.name)) found = true;
            }
        }
        errdefer std.debug.print("wanted {q} in:\n{s}\n", .{ case.name, page.text });
        try testing.expect(found);
    }
}
// reference: src/harness/scout_query_boundary_test.odin:71
// Composed queries have no inventory grant in this receiver; vary the real read scope.
test "scout public pin: external source policy and generated exclusions" {
    var host: Fixture = undefined;
    host.init();
    defer host.deinit();
    var external: Fixture = undefined;
    external.init();
    defer external.deinit();
    try external.files(&.{
        .{ "safe/a.odin", "package fixture\nalpha :: proc() { allowed := 31; _ = allowed }\n" },
        .{ "safe/private.odin", "package fixture\nDENIED_CANARY :: 1\n" },
        .{ "safe/vendor/dep.odin", "package fixture\nDEPENDENCY_CANARY :: 1\n" },
        .{ "safe/generated.odin", "// Code generated automatically. DO NOT EDIT.\n" ++
            "package fixture\nGENERATED_CANARY :: 1\n" },
        .{ "safe/.ignore", "ignored.odin\n" },
        .{ "safe/ignored.odin", "package fixture\nIGNORED_CANARY :: 1\n" },
    });
    const arena = host.arena();
    const safe = try external.tmp.dir.realPathFileAlloc(testing.io, "safe", arena);
    const private = try std.fs.path.join(arena, &.{ safe, "private.odin" });
    try external.tmp.dir.symLink(testing.io, private, "safe/link.odin", .{});
    const args = try arena.print(
        "{{\"path\":{f},\"queries\":[{{\"id\":\"a\",\"op\":\"occurrences\"," ++
            "\"pattern\":\"CANARY\"}}],\"view\":\"full\"}}",
        .{std.json.fmt(safe, .{})},
    );
    var receiver = try host.scout();
    var deny_root = true;
    receiver.read_scope = .{ .context = &deny_root, .check = external_source_scope };
    const denied = try receiver.call(arena, args, false);
    errdefer std.debug.print("denied:\n{s}\n", .{denied.text});
    try testing.expect(denied.failed);
    try testing.expect(!contains(denied.text, "CANARY"));
    deny_root = false;
    const allowed = try receiver.call(arena, args, false);
    errdefer std.debug.print("allowed:\n{s}\n", .{allowed.text});
    try testing.expect(!allowed.failed);
    try testing.expect(!contains(allowed.text, "CANARY"));
    try testing.expect(!contains(allowed.text, "private.odin"));
    try testing.expect(!contains(allowed.text, "link.odin"));
}

fn external_source_scope(
    context: *anyopaque,
    _: Allocator,
    path: []const u8,
) Allocator.Error![]const u8 {
    const deny_root: *const bool = @ptrCast(context);
    if (deny_root.*) return "no source permission";
    if (std.mem.endsWith(u8, path, "private.odin")) return "private";
    return "";
}

// reference: src/harness/scout_render.odin:399
// no reference test: grep scout_render_narrow; the prefix test stops before the read hint.
// Approved format-slip difference: live case PROBE162docs, without the session ID.
test "reference scout: exhausted scope shows the read hint" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const padding_bytes = 512 * 1024;
    const padding = try arena.alloc(u8, padding_bytes);
    @memset(padding, '\n');
    try fixture.files(&.{
        .{ "src/a.odin", "package a\nmarker :: 1\n" },
        .{ "docs/a.md", try arena.print("# marker\n{s}", .{padding}) },
        .{ "tools/t.txt", try arena.print("marker\n{s}", .{padding}) },
    });
    var scout = try fixture.scout();
    var store: Store = .init(testing.allocator, "ab".*);
    defer store.deinit();
    store.root = scout.tree.checkout;
    scout.store = &store;
    scout.session = "scope";
    const args = "{\"path\":\"docs\",\"queries\":[{\"id\":\"h\",\"op\":\"occurrences\"," ++
        "\"pattern\":\"marker\"}]}";
    const result = try scout.call(arena, args, false);
    try testing.expect(!result.failed);
    const evidence, const body = std.mem.cutScalar(u8, result.text, '\n') orelse
        return error.TestUnexpectedResult;
    try testing.expectStringStartsWith(evidence, "Evidence s1-");
    try testing.expectEqualStrings(
        "h (occurrences): no_match; partial\n" ++
            "  Stopped: source size bound; 0 files searched; " ++
            "no match here does not establish absence. Not searched: docs/ (1 file). Next: " ++
            "no narrower scope than docs; read known line ranges with " ++
            "tools.read{path=\"docs\",offset=N,limit=M}\n",
        body,
    );
}
