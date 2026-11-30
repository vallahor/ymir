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
const pages = @import("inventory_page.zig");
const scan_packet = @import("inventory_packet.zig");
const ScanError = std.json.ParseError(std.json.Scanner) || error{TestUnexpectedResult};
const expect = testing.expect;
const equal = testing.expectEqual;
const strings = testing.expectEqualStrings;
const Item = struct {
    path: []const u8,
    kind: pages.Kind,
    symbols: []const struct { name: []const u8 } = &.{},
    measured_files: u32 = 0,
    @"error": []const u8 = "",
    language: []const u8 = "",
};
const Page = struct {
    path: []const u8,
    note: []const u8 = "",
    text: []const u8,
    counts: struct { files: u32, measured_files: u32 },
    retrieval: pages.Retrieval,
    items: []const Item,
    more: bool = false,
    scan_partial: bool = false,
};

// reference: src/harness/scout_scan_words_test.odin:15
fn scan_page(
    arena: Allocator,
    receiver: *scout_tool.Scout,
    args: []const u8,
) ScanError!Page {
    const outcome = try scan_result(arena, receiver, args);
    const result = switch (outcome) {
        .ready => |ready| ready.encoded,
        .failure => |reason| {
            std.debug.print("scan {s}: {s}\n", .{ args, reason });
            return error.TestUnexpectedResult;
        },
    };
    errdefer std.debug.print("scan {s}:\n{s}\n", .{ args, result });
    try testing.expect(result.len <= OUTPUT_BYTES_MAX);
    return std.json.parseFromSliceLeaky(Page, arena, result, .{ .ignore_unknown_fields = true });
}

fn scan_result(
    arena: Allocator,
    receiver: *scout_tool.Scout,
    args: []const u8,
) ScanError!scan_packet.Outcome {
    const controls = @import("inventory_controls.zig");
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{});
    try testing.expect(value == .object);
    const options = switch (try controls.parse(arena, value)) {
        .ready => |options| options,
        .failure => |reason| return .{ .failure = reason },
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
    if (try scan_packet.blocked(arena, source, roots)) |reason| return .{ .failure = reason };
    return scan_packet.make(arena, &context, value, roots, options, null, null);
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
// The direct scan and the scout queries (lines 203-217), not the explore block.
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
    const missing = "kotlin grammar is not installed; fix: ";
    const kt = try fixture.page("{\"path\":\"app\",\"json\":true}");
    errdefer std.debug.print("kotlin page:\n{s}\n", .{kt.text});
    try testing.expectEqual(1, kt.items.len);
    try testing.expect(contains(kt.items[0].@"error", missing));
    // no reference test: the reference binary names "kotlin" for app/App.kt (ledger_harness.tsv
    // row harness/test_explore_go_rust_and_missing_grammar).
    try testing.expectEqualStrings("kotlin", kt.items[0].language);
    var receiver = try fixture.scout();
    const q = try receiver.call(fixture.arena(), "{\"path\":\".\",\"queries\":[" ++
        "{\"id\":\"g\",\"op\":\"symbols\",\"path\":\"cmd\"}," ++
        "{\"id\":\"r\",\"op\":\"definition\",\"symbol\":\"parse_flags\"}," ++
        "{\"id\":\"k\",\"op\":\"symbols\",\"path\":\"app\"}],\"view\":\"full\"}", false);
    errdefer std.debug.print("queries:\n{s}\n", .{q.text});
    const wanted = [_][]const u8{
        "function,run_search",
        "src/lib.rs",
        "function,parse_flags",
        "partial syntax coverage; " ++ missing,
    };
    for (wanted) |s| try testing.expect(contains(q.text, s));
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

fn private_metadata(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return if (std.mem.endsWith(u8, path, "/private")) "denied" else "";
}

fn all_metadata(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error![]const u8 {
    return "denied";
}

fn no_metadata(context: *anyopaque, _: Allocator, _: []const u8) Allocator.Error![]const u8 {
    const calls: *u8 = @ptrCast(context);
    calls.* +|= 1;
    return "cancelled metadata policy invoked";
}

fn cancelled_io_check(_: ?*anyopaque) std.Io.Cancelable!void {
    return error.Canceled;
}

fn cancelled_io_rearm(_: ?*anyopaque) void {}

// reference: src/harness/scout_scopes_test.odin:54
test "reference scout inventory: metadata guard and pre-cancellation" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    try fixture.files(&.{ .{ "public", "visible" }, .{ "private", "SECRET_CONTENT" } });
    const arena = fixture.arena();
    var receiver = try fixture.scout();
    const root = receiver.tree.checkout;
    // The reference calls its inventory route directly; select that route here too.
    const encoded_root = std.json.fmt(root, .{});
    const path = try arena.print("{{\"path\":{f},\"mode\":\"tree\"}}", .{encoded_root});
    const json_path = try arena.print(
        "{{\"path\":{f},\"mode\":\"tree\",\"json\":true}}",
        .{encoded_root},
    );
    var token: u8 = 0;
    // The server has one scope for metadata and reads; test that fallback on both formats.
    receiver.read_scope = .{ .context = &token, .check = private_metadata };
    const json = try receiver.call(arena, json_path, false);
    errdefer std.debug.print("Inventory: {s}\n", .{json.text});
    try expect(!json.failed);
    try expect(contains(json.text, "\"path\":\"public\""));
    try expect(!contains(json.text, "\"path\":\"private\""));
    try expect(!contains(json.text, "SECRET_CONTENT"));
    const Shape = struct { scan_partial: bool = false };
    const page = try std.json.parseFromSliceLeaky(Shape, arena, json.text, .{
        .ignore_unknown_fields = true,
    });
    try expect(page.scan_partial);
    const readable = try receiver.call(arena, path, false);
    try expect(!readable.failed);
    try expect(contains(readable.text, "public"));
    try expect(!contains(readable.text, "\nprivate ("));
    try expect(!contains(readable.text, "SECRET_CONTENT"));
    receiver.read_scope = .{ .context = &token, .check = all_metadata };
    try expect((try receiver.call(arena, path, false)).failed);

    var vtable = testing.io.vtable.*;
    vtable.checkCancel = cancelled_io_check;
    vtable.recancel = cancelled_io_rearm;
    receiver.io = .{ .userdata = testing.io.userdata, .vtable = &vtable };
    receiver.read_scope = .{ .context = &token, .check = no_metadata };
    try expect_cancelled_inventory(&receiver, arena, path);
    const stopped = try receiver.call(arena, path, false);
    try equal(0, token);
    try expect(stopped.failed);
    try expect(contains(stopped.text, "cancelled"));
}

fn expect_cancelled_inventory(
    receiver: *scout_tool.Scout,
    arena: Allocator,
    args: []const u8,
) !void {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, args, .{});
    var source = receiver.tree;
    source.read_scope = receiver.read_scope;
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
    const stopped = try scan_packet.make(arena, &context, value, &.{"."}, .{}, null, null);
    try expect(stopped == .failure);
    try expect(contains(stopped.failure, "cancelled"));
}

// reference: src/harness/scout_scan_io_test.odin:48
test "reference scout inventory: ignore limit and linked roots" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const huge = try arena.alloc(u8, FILE_BYTES_MAX + 1);
    @memset(huge, 'x');
    try fixture.files(&.{
        .{ "rules", "hidden.py\n" },             .{ "huge", huge }, .{ ".ignore", huge },
        .{ "git-control", "gitdir: nowhere\n" },
    });
    try fixture.tmp.dir.symLink(testing.io, "rules", ".gitignore", .{});
    try fixture.tmp.dir.symLink(testing.io, ".", "link", .{ .is_directory = true });
    var receiver = try fixture.scout();
    const page = try scan_page(arena, &receiver, "{\"json\":true}");
    try expect(page.scan_partial);
    try expect(contains(page.text, "ignore limit"));
    try expect_link_refused(&receiver, arena, "{\"path\":\"link\"}");
    try fixture.put("nested/code.py", "def target(): pass\n");
    try expect_link_refused(&receiver, arena, "{\"path\":\"link/nested\"}");
}

fn expect_link_refused(receiver: *scout_tool.Scout, arena: Allocator, args: []const u8) !void {
    const denied = try receiver.call(arena, args, false);
    try expect(denied.failed);
    try expect(contains(denied.text, "non-symlink"));
}

// reference: src/harness/scout_query_fit_test.odin:90
test "reference scout query: complete misses and literal note" {
    var fixture: Fixture = undefined;
    fixture.init();
    defer fixture.deinit();
    const code = "package fixture\nalpha :: 1\n";
    try fixture.files(&.{ .{ "src/f_0.odin", code }, .{ "src/f_1.odin", code } });
    const arena = fixture.arena();
    var receiver = try fixture.scout();
    const miss = try receiver.call(arena, "{\"path\":\"src\",\"queries\":[" ++
        "{\"id\":\"r\",\"op\":\"occurrences\",\"pattern\":\"alpha|beta_zz\"}," ++
        "{\"id\":\"p\",\"op\":\"occurrences\",\"pattern\":\"beta_zz\"}]}", false);
    try expect(!miss.failed);
    try strings(
        "Retention: unavailable\nr (occurrences): no_match\n  Complete: 2 files searched.\n" ++
            "  Note: pattern is literal, not a regex; search each alternative separately.\n" ++
            "p (occurrences): no_match\n  Complete: 2 files searched.\n",
        miss.text,
    );
    const none = try receiver.call(arena, "{\"path\":\"src\",\"queries\":[" ++
        "{\"id\":\"s\",\"op\":\"symbols\",\"symbol\":\"gamma_zz\"}," ++
        "{\"id\":\"f\",\"op\":\"files\",\"pattern\":\"zz_none\"}]}", false);
    try expect(!none.failed);
    try equal(2, std.mem.count(u8, none.text, "Complete: 2 files searched"));

    const packet_module = @import("packet.zig");
    var packet: packet_module.Packet = .{ .usage = .{ .metadata_entries = 9 } };
    try packet.queries.appendSlice(arena, &.{
        .{
            .id = "s",
            .op = .symbols,
            .status = .no_match,
            .partial = true,
            .coverage = .lsp,
            .detail = "syntax",
            .stop = .{ .deadline = true, .parses = true },
            .searched = 4,
        },
        .{
            .id = "b",
            .op = .files,
            .status = .budget_exhausted,
            .partial = true,
            .coverage = .none,
            .stop = .{ .output = true },
            .searched = 7,
        },
    });
    const stopped = try @import("render.zig").render(arena, &packet, .null, "");
    try strings(
        "s (symbols): no_match; partial\n" ++
            "  Stopped: deadline 15s, parse budget; 4 files searched; " ++
            "no match here does not establish absence. Next: rerun query s with a narrower path\n" ++
            "  syntax\nb (files): budget_exhausted; partial\n" ++
            "  Stopped: output budget; 7 files searched; unlisted matches may exist. " ++
            "Next: rerun query b with a narrower path\n",
        stopped,
    );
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

// reference: src/harness/scout_scan_select_test.odin:43
// The focused page is private-only. Exercise the detector and the reachable definitions scan.
test "scan ledger select: generated banners are not literals" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const arena = f.arena();
    var generated: @import("inventory_rules.zig").Generated = .{};
    for ([_][]const u8{
        "// Code generated by tool. DO NOT EDIT.\npackage p",
        "/* Auto-generated; do not edit */\nint x;",
    }) |source| try expect(try generated.detect(arena, "source.odin", source));
    for ([_][]const u8{
        "package p\nmarker :: \"generated; do not edit\"",
        "x = 'generated; do not edit'",
        "// detector checks generated and do not edit strings\npackage p",
        "package p\n// Generated; do not edit",
        "\"\"\"\n# Generated; do not edit\n\"\"\"",
    }) |source| try expect(!try generated.detect(arena, "source.odin", source));
    try expect(try generated.detect(arena, "source.py", "# Generated by tool; do not edit\nx = 1"));
    try expect(try generated.detect(
        arena,
        "source.c",
        "/*\n * Code generated by tool. DO NOT EDIT.\n */\nint x;",
    ));
    try expect(!try generated.detect(arena, "source.c", "--generated; // do not edit"));
    try f.put("source.py", "marker = 'generated; do not edit'\ndef target():\n    pass\n");
    const p = try f.page("{\"mode\":\"definitions\",\"json\":true}");
    try equal(1, p.items.len);
    try equal(.file, p.items[0].kind);
    try equal(1, p.items[0].symbols.len);
}

// reference: src/harness/scout_scan_core_test.odin:34
// The focused miss is private-only. Check the other four scan requests on the same fixture.
test "scan ledger core: inventory file scope and compatibility" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.files(&.{
        .{ "child/a.py", "def target():\n    pass\n" },
        .{ "child/sibling.py", "def other():\n    pass\n" },
    });
    const p = try f.page("{\"path\":\"child/a.py\",\"json\":true}");
    try equal(1, p.items.len);
    try strings("a.py", p.items[0].path);
    try equal(.file, p.items[0].kind);
    try equal(1, p.items[0].symbols.len);
    try strings("target", p.items[0].symbols[0].name);
    try strings("child", p.path);
    try equal(1, p.counts.files);
    try expect(contains(p.text, "file scope: child/a.py"));
    try expect(!contains(p.text, "sibling"));

    const q = try f.page("{\"path\":\"child/a.py\",\"mode\":\"tree\",\"json\":true}");
    try equal(1, q.items.len);
    try equal(0, q.items[0].symbols.len);
    try expect(contains(q.text, "read{path=\"child/a.py\",outline=true}"));

    const end = try f.page("{\"path\":\"child/a.py\",\"offset\":1,\"json\":true}");
    try equal(0, end.items.len);
    try expect(!end.more);
    const dir = try f.page("{\"path\":\"child\",\"json\":true}");
    try equal(2, dir.items.len);
    try expect(contains(dir.note, BACKEND_NOTE));
    try expect(!contains(dir.text, "file scope:"));
}

const BACKEND_NOTE = "candidate backend: Odin guarded scan; fff bypassed (cold git-root " ++
    "indexing; warm live search lacks admitted-input/cancel bounds); rg bypassed (runner lacks " ++
    "admitted-input/time/output bounds); neither accelerator attempted";

fn deny_all(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error![]const u8 {
    return "denied";
}

fn deny_child(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return if (contains(path, "/child")) "denied" else "";
}

fn expect_scan_cancelled(f: *Fixture, receiver: *scout_tool.Scout, args: []const u8) !void {
    var task = try testing.io.concurrent(call_cancelled_scan, .{ f.arena(), receiver, args });
    const result = try task.cancel(testing.io);
    try expect(result == .failure);
    try strings("scout cancelled", result.failure);
}

fn call_cancelled_scan(
    arena: Allocator,
    receiver: *scout_tool.Scout,
    args: []const u8,
) (ScanError || error{Timeout})!scan_packet.Outcome {
    var never: std.Io.Event = .unset;
    never.waitTimeout(testing.io, .{ .duration = .{
        .clock = .awake,
        .raw = .fromSeconds(10),
    } }) catch |err| switch (err) {
        error.Canceled => testing.io.recancel(),
        error.Timeout => return error.Timeout,
    };
    return scan_result(arena, receiver, args);
}

// reference: src/harness/scout_scan_core_test.odin:59
test "scan ledger core: file bounds and guards" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.files(&.{
        .{ "a.py", "def target():\n    pass\n" },
        .{ "large.py", try repeat(f.arena(), 'x', FILE_BYTES_MAX + 1) },
        .{ "binary.py", "a\x00b" },
    });
    const arena = f.arena();
    for ([_][]const u8{ "large.py", "binary.py" }) |path| {
        const args = try arena.print("{{\"path\":{f},\"json\":true}}", .{std.json.fmt(path, .{})});
        const p = try f.page(args);
        try equal(1, p.items.len);
        try equal(0, p.items[0].measured_files);
        try expect(p.items[0].@"error".len > 0);
        try equal(0, p.items[0].symbols.len);
        try expect(p.text.len + 128 <= OUTPUT_BYTES_MAX);
    }
    var receiver = try f.scout();
    receiver.read_scope = .{ .context = &f, .check = deny_all };
    const args = "{\"path\":\"a.py\"}";
    const denied = try scan_result(arena, &receiver, args);
    try expect(denied == .failure);
    try expect(contains(denied.failure, "blocked"));
    receiver.read_scope = null;
    try expect_scan_cancelled(&f, &receiver, args);

    const target = try f.tmp.dir.realPathFileAlloc(testing.io, "a.py", arena);
    try f.tmp.dir.symLink(testing.io, target, "link.py", .{});
    const link = try receiver.call(arena, "{\"path\":\"link.py\"}", false);
    try expect(link.failed);
    try expect(contains(link.text, "non-symlink"));

    receiver.bounds.source_bytes_max = 1;
    const p = try scan_page(arena, &receiver, "{\"path\":\"a.py\",\"json\":true}");
    try equal(0, p.retrieval.io_bytes);
    try equal(0, p.retrieval.source_bytes);
    try equal(1, p.items.len);
    try expect(p.items[0].@"error".len > 0);
}

// reference: src/harness/scout_scan_core_test.odin:108
test "scan ledger core: bounds read scope cancel and controls" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.put("child/a.py", "def target():\n    pass\n");
    var receiver = try f.scout();
    const arena = f.arena();
    for ([_][]const u8{
        "[]",
        "{\"depth\":0}",
        "{\"depth\":1.5}",
        "{\"offset\":-1}",
        "{\"offset\":null}",
        "{\"limit\":20001}",
        "{\"limit\":\"1\"}",
        "{\"mode\":\"uses\"}",
        "{\"budget\":1000}",
        "{\"bytes\":1000}",
        "{\"focus\":1}",
        "{\"watch\":1}",
        "{\"path\":\"missing\"}",
    }) |args| {
        const result = try receiver.call(arena, args, false);
        errdefer std.debug.print("scout {s}: {s}\n", .{ args, result.text });
        try expect(result.failed);
    }
    const request = "{\"json\":true}";
    try expect_scan_cancelled(&f, &receiver, request);
    receiver.read_scope = .{ .context = &f, .check = deny_child };
    const denied = try scan_page(arena, &receiver, request);
    try expect(denied.scan_partial);
    try equal(0, denied.counts.files);
    try expect(contains(denied.text, "read blocked"));
    receiver.read_scope = null;

    // Source and IO receipts expose the same budget and empty data invariant as scan nodes.
    receiver.bounds.source_bytes_max = 1;
    const short = try scan_page(arena, &receiver, request);
    try equal(0, short.retrieval.io_bytes);
    try equal(0, short.retrieval.source_bytes);
    try equal(0, short.counts.measured_files);
    receiver.bounds.source_bytes_max = FILE_BYTES_MAX;
    const full = try scan_page(arena, &receiver, request);
    try expect(full.retrieval.io_bytes > 0);
    try expect(full.retrieval.io_bytes <= FILE_BYTES_MAX);
    try f.tmp.dir.deleteFile(testing.io, "child/a.py");
}

// reference: src/harness/scout_scan_backend_test.odin:23
// Check the same admission guard on the reachable inventory route without private focus.
test "scan ledger backend: bypass does not hide partial admission" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    try f.files(&.{
        .{ "allowed.py", "def target():\n    return 1\n" },
        .{ "denied.py", "def target():\n    return 2\n" },
    });
    var receiver = try f.scout();
    receiver.read_scope = .{ .context = &f, .check = deny_test_file };
    const result = try receiver.call(f.arena(), "{\"mode\":\"definitions\",\"json\":true}", false);
    try expect(!result.failed);
    const p = try std.json.parseFromSliceLeaky(Page, f.arena(), result.text, .{
        .ignore_unknown_fields = true,
    });
    try expect(p.scan_partial);
    try expect(contains(p.note, BACKEND_NOTE));
    try expect(!contains(p.text, "denied.py"));
}

fn deny_test_file(_: *anyopaque, _: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return if (std.mem.endsWith(u8, path, "/denied.py")) "test denial" else "";
}
