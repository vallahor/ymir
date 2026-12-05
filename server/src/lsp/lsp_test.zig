//! The lsp client against a fake language server (server/tests/lsp/fake_server.zig, built by
//! build.zig): initialize, each request kind, push and pull diagnostics, a crash, a timeout and
//! a missing server. Each case runs in a private temp folder.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;
const languages = @import("../settings/languages.zig");
const layers = @import("../settings/layers.zig");
const guard = @import("../sandbox/guard.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const FakeClock = @import("../clock.zig").FakeClock;
const paths = @import("../platform/paths.zig");
const LineFinder = @import("../scout/line_finder.zig").LineFinder;
const Servers = @import("servers.zig");
const client_module = @import("client.zig");
const Client = client_module.Client;
const Request = client_module.Request;
const tool_module = @import("tool.zig");
const catalog_module = @import("../codemode/catalog.zig");
const codemode = @import("../codemode/codemode.zig");
const scout_tool = @import("../scout/tool.zig");
const query = @import("../scout/query.zig");
const DiskTree = @import("../scout/tree.zig").DiskTree;
const TreeFinder = @import("../syntax/tree_finder.zig");
const Check = @import("../checks/Check.zig");
const CheckCatalog = @import("../runner/CheckCatalog.zig");
const checks_config = @import("../codemode/checks_config.zig");
const seam = @import("../runner/agent.zig");
const FAKE_LSP = @import("test_options").fake_lsp;

const PLAIN: guard.Guard = .{ .kind = .passthrough, .available = false };
const SOURCE = "fn alpha() {\n  beta(alpha)\n}\n";
const WAIT_MS_MAX: u32 = 5000;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    workspace: []const u8,
    table: languages.Table,
    system: SystemClock,
    servers: Servers,
    admission: @import("../sandbox/admission.zig"),
    line_finder: LineFinder = .{},
    client: Client,

    const Setup = struct { request_ns: u64 = 10 * std.time.ns_per_s };

    fn init(fixture: *Fixture, setup: Setup) !void {
        const io = testing.io;
        fixture.system = .init(io);
        fixture.admission = .{};
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.arena_state = .init(testing.allocator);
        errdefer fixture.arena_state.deinit();
        const arena = fixture.arena_state.allocator();
        try fixture.tmp.dir.createDirPath(io, "ws/sub");
        for ([_][]const u8{
            "ws/a.fk",
            "ws/c.fkc",
            "ws/h.fkh",
            "ws/s.fks",
            "ws/p.fkp",
            "ws/f.fkf",
            "ws/m.lua",
            "ws/sub/b.fk",
        }) |name| {
            try fixture.tmp.dir.writeFile(io, .{ .sub_path = name, .data = SOURCE });
        }
        try fixture.tmp.dir.writeFile(
            io,
            .{
                .sub_path = "ws/m.lua",
                .data = "local function alpha()\n  return beta(alpha)\nend\n",
            },
        );
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "ws/sub/fake.json", .data = "{}" });
        try fixture.tmp.dir.writeFile(
            io,
            .{ .sub_path = "ws/z.zig", .data = "fn alpha() void {\n    _ = alpha;\n}\n" },
        );
        try fixture.tmp.dir.writeFile(
            io,
            .{ .sub_path = "ws/h.py", .data = "def alpha():\n    return alpha\n" },
        );
        const base = try paths.real_path(
            arena,
            io,
            try fixture.tmp.dir.realPathFileAlloc(io, ".", arena),
        );
        fixture.workspace = try std.fs.path.join(arena, &.{ base, "ws" });
        // The build gives a path relative to the build root; the servers start in the workspace.
        const fake = std.json.fmt(try Io.Dir.cwd().realPathFileAlloc(io, FAKE_LSP, arena), .{});
        fixture.table = try languages.merge(arena, &.{try arena.print(
            \\[{{"id":"fake","extensions":[".fk"],"lsp":{{"id":"fake-lsp","markers":["fake.json"],"command":[{f},"serve"],"init":{{"probe":7}}}}}},
            \\ {{"id":"fake-crash","extensions":[".fkc"],"lsp":{{"id":"fake-crash","command":[{f},"crash"]}}}},
            \\ {{"id":"fake-hang","extensions":[".fkh"],"lsp":{{"id":"fake-hang","command":[{f},"hang"]}}}},
            \\ {{"id":"fake-settle","extensions":[".fks"],"lsp":{{"id":"fake-settle","command":[{f},"settle"]}}}},
            \\ {{"id":"fake-pull","extensions":[".fkp"],"lsp":{{"id":"fake-pull","command":[{f},"pull"]}}}},
            \\ {{"id":"fake-pull-fail","extensions":[".fkf"],"lsp":{{"id":"fake-pull-fail","command":[{f},"pull_fail"]}}}},
            \\ {{"id":"fake-drop-open","extensions":[".fkd"],"lsp":{{"id":"fake-drop-open","command":[{f},"drop_open"]}}}},
            \\ {{"id":"fake-end-on-open","extensions":[".fke"],"lsp":{{"id":"fake-end-on-open","command":[{f},"end_on_open"]}}}},
            \\ {{"id":"fake-block-write","extensions":[".fkb"],"lsp":{{"id":"fake-block-write","command":[{f},"block_write"]}}}},
            \\ {{"id":"fake-slow-reply","extensions":[".fkw"],"lsp":{{"id":"fake-slow-reply","command":[{f},"slow_reply"]}}}},
            \\ {{"id":"lua","lsp":{{"id":"lua-missing","command":["ymir-no-such-language-server"]}}}},
            \\ {{"id":"zig","lsp":{{"id":"fake-zig","command":[{f},"serve"]}}}},
            \\ {{"id":"python","lsp":{{"id":"fake-python-hang","command":[{f},"hang"]}}}}]
        , .{ fake, fake, fake, fake, fake, fake, fake, fake, fake, fake, fake, fake })});
        try fixture.servers.start(.{
            .gpa = testing.allocator,
            .io = io,
            .clock = fixture.system.clock(),
            .guard = PLAIN,
            .env = try arena.dupe([]const u8, &.{
                "PATH=/usr/bin:/bin",
                try arena.print("HOME={s}", .{base}),
            }),
        });
        fixture.client = .init(.{
            .gpa = testing.allocator,
            .io = io,
            .clock = fixture.system.clock(),
            .servers = &fixture.servers,
            .admission = &fixture.admission,
            .workspace = fixture.workspace,
            .path_env = "/usr/bin:/bin",
            .fallback = fixture.line_finder.finder(),
            .request_ns = setup.request_ns,
            // Cold debug fake_lsp launch + 3000-row relation payload + Debug JSON scan takes
            // ~120 ms idle and can exceed the 1 s production scout budget under -j load; line 292
            // still tests the exploration deadline deterministically with deadline = 0.
            .scout_ns = setup.request_ns,
        });
        // The servers line has its own test; the other cases read later answers.
        fixture.client.introduced.store(true, .release);
    }

    fn use_cached_definition_server(fixture: *Fixture) !void {
        const arena = fixture.arena_state.allocator();
        const executable = try Io.Dir.cwd().realPathFileAlloc(testing.io, FAKE_LSP, arena);
        try fixture.tmp.dir.symLink(testing.io, executable, "ols", .{});
        const alias = try std.fs.path.join(arena, &.{ std.fs.path.dirname(fixture.workspace).?, "ols" });
        fixture.table = try languages.merge(arena, &.{try arena.print(
            \\[{{"id":"zig","lsp":{{"id":"known-cache","command":[{f},"serve"]}}}}]
        , .{std.json.fmt(alias, .{})})});
    }

    fn deinit(fixture: *Fixture) void {
        fixture.client.deinit();
        fixture.servers.deinit();
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn call(fixture: *Fixture, args: []const u8) !catalog_module.Result {
        var tool: tool_module.LspTool = .{ .client = &fixture.client, .table = &fixture.table };
        return tool.call(fixture.arena_state.allocator(), args, false);
    }

    fn expect_tool_text(fixture: *Fixture, args: []const u8, expected: []const u8) !void {
        const result = try fixture.call(args);
        try testing.expectEqualStrings(expected, result.text);
        try testing.expect(!result.failed);
    }

    fn expect_tool_failure(fixture: *Fixture, args: []const u8, expected: []const u8) !void {
        const result = try fixture.call(args);
        try testing.expectEqualStrings(expected, result.text);
        try testing.expect(result.failed);
    }

    fn write(fixture: *Fixture, path: []const u8, data: []const u8) !void {
        try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn ask(fixture: *Fixture, request: Request) !client_module.Answer {
        return fixture.client.ask(fixture.arena_state.allocator(), &fixture.table, request);
    }

    /// The lsp tool over `folder` of the temp folder as the workspace, with the fixture's
    /// servers and table.
    fn call_in(fixture: *Fixture, folder: []const u8, args: []const u8) !catalog_module.Result {
        const arena = fixture.arena_state.allocator();
        const base = std.fs.path.dirname(fixture.workspace).?;
        var client: Client = .init(.{
            .gpa = testing.allocator,
            .io = testing.io,
            .clock = fixture.system.clock(),
            .servers = &fixture.servers,
            .admission = &fixture.admission,
            .workspace = try std.fs.path.join(arena, &.{ base, folder }),
            .path_env = "/usr/bin:/bin",
            .fallback = fixture.line_finder.finder(),
            .request_ns = 10 * std.time.ns_per_s,
        });
        defer client.deinit();
        client.introduced.store(true, .release);
        var tool: tool_module.LspTool = .{ .client = &client, .table = &fixture.table };
        return tool.call(arena, args, false);
    }
};

fn expect_contains(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) return;
    std.debug.print("expected \"{s}\" in:\n{s}\n", .{ part, text });
    return error.TestUnexpectedResult;
}

test "scout client: reject an oversized relation result and changed targets" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.use_cached_definition_server();
    const repo = try fixture.tmp.dir.openDir(testing.io, "ws", .{});
    defer repo.close(testing.io);
    var disk: DiskTree = .{ .io = testing.io, .root = repo };
    var tree = disk.tree();
    tree.checkout = fixture.workspace;
    var finder: TreeFinder = .{ .io = testing.io };
    defer finder.deinit();
    var receiver: scout_tool.Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = finder.finder(),
        .store = null,
        .session = "",
        .inventory_settings = &fixture.table,
        .inventory_client = &fixture.client,
    };
    const data = "fn alpha() void {\n    _ = alpha;\n}\n";
    try repo.writeFile(testing.io, .{ .sub_path = "large_relations.zig", .data = data });
    const large = try receiver.call(arena, "{\"path\":\"large_relations.zig\",\"depth\":1}", false);
    try testing.expect(!large.failed);
    try expect_contains(
        large.text,
        "navigation error: relation response exceeds bounded parse limit",
    );
    try testing.expect(std.mem.find(u8, large.text, "[relation ") == null);
    try repo.writeFile(testing.io, .{ .sub_path = "use.zig", .data = data });
    const args = "{\"path\":\"use.zig\",\"depth\":1}";
    const fresh = try receiver.call(arena, args, false);
    try expect_contains(fresh.text, "[relation use.zig:1-1 -> use.zig:2-2");
    try repo.writeFile(testing.io, .{ .sub_path = "use.zig", .data = data ++ "// edit\n" });
    const stale = try receiver.call(arena, args, false);
    try testing.expect(!stale.failed);
    try testing.expect(std.mem.find(u8, stale.text, "[relation ") == null);
    try expect_contains(stale.text, "rejected targets 2");
}

test "scout client: oversized relation check survives slow server startup within request_ns" {
    // skip: POSIX socketpair stdio is not supported on Windows.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const SlowStartClock = struct {
        reads: std.atomic.Value(u32) = .init(0),
        fn clock(self: *@This()) @import("../clock.zig").Clock {
            return .{ .context = self, .vtable = &.{
                .monotonic_ns = monotonic_ns,
                .wall_ms = wall_ms,
            } };
        }
        fn monotonic_ns(context: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(context));
            // Simulate 1.2 s of CPU/IO stall after the scout deadline is armed.
            const n = self.reads.fetchAdd(1, .acq_rel);
            return if (n >= 2) 1_200 * std.time.ns_per_ms else 0;
        }
        fn wall_ms(_: *anyopaque) i64 {
            return 1_000;
        }
    };
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var slow: SlowStartClock = .{};
    fixture.client.options.clock = slow.clock();
    const arena = fixture.arena_state.allocator();
    try fixture.use_cached_definition_server();
    const repo = try fixture.tmp.dir.openDir(testing.io, "ws", .{});
    defer repo.close(testing.io);
    var disk: DiskTree = .{ .io = testing.io, .root = repo };
    var tree = disk.tree();
    tree.checkout = fixture.workspace;
    var finder: TreeFinder = .{ .io = testing.io };
    defer finder.deinit();
    var receiver: scout_tool.Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = finder.finder(),
        .store = null,
        .session = "",
        .inventory_settings = &fixture.table,
        .inventory_client = &fixture.client,
    };
    const data = "fn alpha() void {\n    _ = alpha;\n}\n";
    try repo.writeFile(testing.io, .{ .sub_path = "large_relations.zig", .data = data });
    const large = try receiver.call(arena, "{\"path\":\"large_relations.zig\",\"depth\":1}", false);
    try testing.expect(!large.failed);
    try expect_contains(
        large.text,
        "navigation error: relation response exceeds bounded parse limit",
    );
}

test "scout client: render symbols failures at the receiver" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const repo = try fixture.tmp.dir.openDir(testing.io, "ws", .{});
    defer repo.close(testing.io);
    var disk: DiskTree = .{ .io = testing.io, .root = repo };
    var tree = disk.tree();
    tree.checkout = fixture.workspace;
    var receiver: scout_tool.Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = fixture.line_finder.finder(),
        .store = null,
        .session = "",
        .inventory_client = &fixture.client,
        .inventory_settings = &fixture.table,
    };
    for ([_][]const u8{ "symbols_error.fk", "ended.fke" }, [_][]const u8{
        "textDocument/documentSymbol: bad", "the server ended",
    }) |path, detail| {
        try repo.writeFile(testing.io, .{ .sub_path = path, .data = "fixture\n" });
        const args = try std.json.Stringify.valueAlloc(arena, .{ .path = path, .depth = 1 }, .{});
        const result = try receiver.call(arena, args, false);
        try testing.expect(!result.failed);
        try expect_contains(
            result.text,
            try arena.print(
                "[LSP {s}: error; {s};",
                .{
                    path,
                    detail,
                },
            ),
        );
    }
    const late = try fixture.client.scout_document(arena, &fixture.table, .{
        .root = fixture.workspace,
        .path = fixture.workspace,
        .bytes = "",
    }, .symbols, 0);
    try testing.expectEqualStrings("exploration deadline reached", late.failed.detail);
    fixture.client.mutex.lockUncancelable(testing.io);
    defer fixture.client.mutex.unlock(testing.io);
    try repo.writeFile(testing.io, .{ .sub_path = "unknown.txt", .data = "x" });
    const busy = try receiver.call(arena, "{\"path\":\"unknown.txt\",\"depth\":1}", false);
    try expect_contains(busy.text, "[LSP unknown.txt: busy; language server is in use;");
}

test "scout client: use admitted bytes when the file becomes a folder" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.tmp.dir.deleteFile(testing.io, "ws/a.fk");
    try fixture.tmp.dir.createDir(testing.io, "ws/a.fk", .default_dir);
    const doc: Client.ScoutDocument = .{
        .path = try std.fs.path.join(
            arena,
            &.{
                fixture.workspace,
                "a.fk",
            },
        ),
        .root = fixture.workspace,
        .bytes = SOURCE,
    };
    const deadline = fixture.system.clock().monotonic_ns() + 5 * std.time.ns_per_s;
    {
        fixture.client.mutex.lockUncancelable(testing.io);
        defer fixture.client.mutex.unlock(testing.io);
        const busy = try fixture.client.scout_document(
            arena,
            &fixture.table,
            doc,
            .symbols,
            deadline,
        );
        try testing.expectEqual(.busy, busy.failed.status);
        try testing.expectEqual(0, fixture.servers.count());
    }
    const answer = try fixture.client.scout_document(
        arena,
        &fixture.table,
        doc,
        .symbols,
        deadline,
    );
    try testing.expect(answer == .ready);
    try expect_contains(try std.json.Stringify.valueAlloc(arena, answer.ready.value, .{}), "alpha");
    const refs = try fixture.client.scout_document(
        arena,
        &fixture.table,
        doc,
        .{ .references = .{
            .line = 0,
            .character = 3,
        } },
        deadline,
    );
    try testing.expect(refs == .ready);
    try testing.expectEqual(1, fixture.servers.count());
}

test "lsp client: initialize sends the table's init options; the root comes from the markers" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const answer = try fixture.ask(.{ .kind = .hover, .path = "a.fk", .symbol = "alpha" });
    try expect_contains(answer.text, "fake hover at 0:3 init={\"probe\":7}");
    const arena = fixture.arena_state.allocator();
    const nested = try std.fs.path.join(arena, &.{ fixture.workspace, "sub/b.fk" });
    const root = try client_module.root_of(
        arena,
        testing.io,
        fixture.workspace,
        nested,
        &.{"fake.json"},
    );
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ fixture.workspace, "sub" }),
        root,
    );
    // A file under another root gets its own server.
    _ = try fixture.ask(.{ .kind = .hover, .path = "sub/b.fk", .symbol = "alpha" });
    try testing.expectEqual(@as(u32, 2), fixture.servers.count());
}

test "lsp client: definition, references, hover, symbols and diagnostics" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const definition = try fixture.ask(
        .{ .kind = .definition, .path = "a.fk", .line = 2, .symbol = "alpha" },
    );
    try expect_contains(definition.text, "a.fk:1:4: fn alpha() {");
    const references = try fixture.ask(.{ .kind = .references, .path = "a.fk", .symbol = "alpha" });
    try testing.expectEqual(@as(usize, 2), references.items.len);
    try testing.expectEqual(@as(u32, 8), references.items[1].column);
    // The first line: count, files, server.
    try testing.expect(std.mem.startsWith(u8, references.text, "2 references in 1 file ("));
    const hover = try fixture.ask(.{ .kind = .hover, .path = "a.fk", .line = 2, .symbol = "beta" });
    try expect_contains(hover.text, "fake hover at 1:2");
    const symbols = try fixture.ask(.{ .kind = .symbols, .path = "a.fk" });
    try expect_contains(symbols.text, "  inner (variable) :2");
    const diagnostics = try fixture.ask(.{ .kind = .diagnostics, .path = "a.fk" });
    try expect_contains(diagnostics.text, "a.fk:2:3: warning: fake warning v1");
    // One server answered every call.
    try testing.expectEqual(@as(u32, 1), fixture.servers.count());
}

test "lsp tool D01: definition includes docs, body and a bounded read hint" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const body: [41][]const u8 = @splat("  beta();\n");
    const visible: [40][]const u8 = @splat("      beta();\n");
    const arena = fixture.arena_state.allocator();
    const source = try std.mem.concat(arena, u8, &.{
        "/// Explain alpha.\nfn alpha() void {\n",
        try std.mem.concat(arena, u8, &body),
        "}\n",
    });
    try fixture.tmp.dir.writeFile(testing.io, .{ .sub_path = "ws/long.zig", .data = source });
    try fixture.expect_tool_text(
        \\{"action":"definition","path":"long.zig","symbol":"alpha"}
    , try std.mem.concat(arena, u8, &.{
        "long.zig:2:4: fn alpha() void {\n    /// Explain alpha.\n",
        try std.mem.concat(arena, u8, &visible),
        "    … 2 more lines to 44 (read path=long.zig offset=43)",
    }));
}

test "lsp tool D02: a reference shows its use kind and enclosing symbol" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "ws/use.zig",
        .data = "fn alpha() void {\n  beta(alpha);\n}\n",
    });
    try fixture.expect_tool_text(
        \\{"action":"references","path":"use.zig","symbol":"alpha"}
    , "1 reference in 1 file (fake-zig)\nuse.zig\n  2:8 [use in alpha]: beta(alpha);");
}

test "lsp tool D03: a definition reference does not repeat its enclosing symbol" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "ws/decl.zig",
        .data = "fn alpha() void {}\n",
    });
    try fixture.expect_tool_text(
        \\{"action":"references","path":"decl.zig","symbol":"alpha"}
    , "1 reference in 1 file (fake-zig)\ndecl.zig\n  1:4 [definition]: fn alpha() void {}");
}

test "lsp probe: a pathless query finds its server in any folder, past large folders" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const io = testing.io;
    // Three folders with more entries than one shared probe budget read, then the one file
    // of a server in a fourth folder.
    for ([_][]const u8{ "probe/a", "probe/b", "probe/c" }) |folder| {
        var dir = try fixture.tmp.dir.createDirPathOpen(io, folder, .{});
        defer dir.close(io);
        for (0..2049) |index| {
            var name_buffer: [16]u8 = undefined;
            const name = try std.mem.print(&name_buffer, "n{d}.txt", .{index});
            try dir.writeFile(io, .{ .sub_path = name, .data = "" });
        }
    }
    try fixture.tmp.dir.createDirPath(io, "probe/src");
    try fixture.write("probe/src/main.fk", SOURCE);
    const result = try fixture.call_in("probe", "{\"action\":\"symbols\",\"query\":\"absent\"}");
    try testing.expectEqualStrings("No symbols match \"absent\".", result.text);
    try testing.expect(!result.failed);
}

test "lsp probe: a dot file names the server; a file in a dot folder does not" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const io = testing.io;
    const args = "{\"action\":\"symbols\",\"query\":\"absent\"}";
    try fixture.tmp.dir.createDirPath(io, "dot_file");
    try fixture.write("dot_file/.only.fk", SOURCE);
    const found = try fixture.call_in("dot_file", args);
    try testing.expectEqualStrings("No symbols match \"absent\".", found.text);
    try testing.expect(!found.failed);
    try fixture.tmp.dir.createDirPath(io, "dot_folder/.hidden");
    try fixture.write("dot_folder/.hidden/main.fk", SOURCE);
    const missed = try fixture.call_in("dot_folder", args);
    try testing.expectEqualStrings(
        "lsp: give path (no server matches the project's files)",
        missed.text,
    );
    try testing.expect(missed.failed);
}

test "lsp tool D04: a workspace query reports outside-only symbols" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"a.fk","query":"outside"}
    , "No symbols in the project match \"outside\" (1 outside it).");
}

test "lsp tool D05: a pathless workspace query reports no symbols" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_text(
        \\{"action":"symbols","query":"absent"}
    , "No symbols match \"absent\".");
}

test "lsp tool D06: workspace symbols stop at fifty and suggest a longer query" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"a.fk","query":"many"}
    , try repeated_text(&fixture, "alpha (function) a.fk:1: fn alpha() {\n", 50, "… 1 more (a longer query narrows them)"));
}

test "lsp tool D07: workspace symbols report both outside and URI-less hits" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"a.fk","query":"mixed"}
    , "alpha (function) a.fk:1: fn alpha() {\n(2 outside the project left out)");
}

test "lsp tool D08: a missing file offers the two symbol lookup routes" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_failure(
        \\{"action":"symbols","path":"typo.fk"}
    , "lsp: no file typo.fk. Do not guess paths: symbols path=<folder> outlines a folder, " ++
        "symbols query=<name> searches the project.");
}

test "lsp tool D09: a directory that cannot be read fails" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "ws/blocked");
    const dir = try fixture.tmp.dir.openDir(testing.io, "ws/blocked", .{});
    defer dir.close(testing.io);
    const mode = (try dir.stat(testing.io)).permissions;
    try dir.setPermissions(testing.io, .fromMode(0));
    defer dir.setPermissions(testing.io, mode) catch |err| {
        std.debug.panic("could not restore fixture permissions: {t}", .{err});
    };
    // A privileged test process can still read the directory.
    if (fixture.tmp.dir.openDir(testing.io, "ws/blocked", .{ .iterate = true })) |opened| {
        opened.close(testing.io);
        // skip: privileged process ignores chmod 0o000 permissions.
        return error.SkipZigTest;
    } else |err| try testing.expectEqual(error.AccessDenied, err);
    try fixture.expect_tool_failure(
        \\{"action":"symbols","path":"blocked"}
    , "lsp: cannot read the folder blocked");
}

test "lsp tool D10: folder symbols stop at the requested file boundary" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "ws/many");
    try fixture.write("ws/many/many_symbols.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"many"}
    , try repeated_text(&fixture, "many/many_symbols.fk:1: fn alpha() {\n", 200, "… (more: ask for one file)"));
}

test "lsp tool D11: folder symbols list visible subfolders in name order" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    for ([_][]const u8{ "ws/folders/z", "ws/folders/.hidden", "ws/folders/a" }) |path|
        try fixture.tmp.dir.createDirPath(testing.io, path);
    try fixture.write("ws/folders/a.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"folders"}
    , "folders/a.fk:1: fn alpha() {\n(subfolders: a, z)");
}

test "lsp tool D12: a folder without recognized files or subfolders says so" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "ws/empty_dir");
    try fixture.write("ws/empty_dir/notes.txt", "Empty\n");
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"empty_dir"}
    , "No source files with a language server in empty_dir.");
}

test "lsp tool D13: a positional request rejects a folder" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_failure(
        \\{"action":"hover","path":"sub","symbol":"alpha"}
    , "lsp: sub is a folder: give a file (symbols takes a folder: the outline of its files)");
}

test "lsp tool D14: a pathless query reports no matching server" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    fixture.table = .{ .entries = &.{} };
    try fixture.expect_tool_failure(
        \\{"action":"symbols","query":"alpha"}
    , "lsp: give path (no server matches the project's files)");
}

test "lsp tool D15: definitions found by line show the syntax-only prefix" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_text(
        \\{"action":"definition","path":"m.lua","symbol":"alpha"}
    , "(no language server for m.lua: declarations found by line)\n" ++
        "m.lua:1: local function alpha()\n      return beta(alpha)\n    end");
}

test "lsp tool D16: a document symbol shows its full line range" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/ranged.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"ranged.fk"}
    , "alpha (function) :1-3");
}

test "lsp tool D17: a single-line document symbol shows one line number" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/one_line.fk", "fn alpha() {}\n");
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"one_line.fk"}
    , "alpha (function) :1");
}

test "lsp tool D18: no document symbols reports the requested path" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/empty.fk", "");
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"empty.fk"}
    , "No symbols in empty.fk.");
}

test "lsp tool D26: definition results cap the list and show the protocol column" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/many_locations.fk", "/*é*/ alpha\n");
    try fixture.expect_tool_text(
        \\{"action":"definition","path":"many_locations.fk","symbol":"alpha"}
    , try repeated_text(&fixture, "many_locations.fk:1:5: /*é*/ alpha\n", 200, "… 1 more"));
}

test "lsp tool D28: no definitions reports the empty result" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/empty.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"definition","path":"empty.fk","symbol":"alpha"}
    , "No definition found.");
}

test "lsp tool D31: the syntax outline suggests grep when cut" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var source: std.ArrayList(u8) = .empty;
    var expected: std.ArrayList(u8) = .empty;
    for (1..202) |line| {
        try source.print(arena, "local function alpha{d}() end\n", .{line});
        if (line <= 200) try expected.print(arena, "alpha{d} (function) :{d}\n", .{ line, line });
    }
    try fixture.write("ws/full.lua", source.items);
    try fixture.expect_tool_text(
        \\{"action":"symbols","path":"full.lua"}
    , try std.mem.concat(fixture.arena_state.allocator(), u8, &.{
        "(no language server for full.lua: declarations found by line)\n", expected.items,
        "… (more: grep the name)",
    }));
}
fn repeated_text(fixture: *Fixture, row: []const u8, count: u32, tail: []const u8) ![]const u8 {
    const arena = fixture.arena_state.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |_| try out.appendSlice(arena, row);
    try out.appendSlice(arena, tail);
    return out.items;
}

test "lsp tool D19: a missing symbol follows its unique workspace location" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/origin.fk", "fn other() {}\n");
    try fixture.expect_tool_text(
        \\{"action":"definition","path":"origin.fk","symbol":"alpha"}
    , "(alpha is in a.fk:1, not in origin.fk)\na.fk:1:4: fn alpha() {\n      beta(alpha)\n    }");
}

test "lsp tool D19: a pathless symbol follows its workspace location" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_text(
        \\{"action":"definition","symbol":"alpha"}
    , "(alpha is in a.fk:1, found by name)\na.fk:1:4: fn alpha() {\n      beta(alpha)\n    }");
}

test "lsp tool D20: several declaration files ask for one path" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/a.fk", "fn ambig() {}\n");
    try fixture.write("ws/sub/b.fk", "fn ambig() {}\n");
    try fixture.expect_tool_failure(
        \\{"action":"definition","symbol":"ambig"}
    , "lsp: \"ambig\" is in several files; ask again with one path:\na.fk:1\nsub/b.fk:1");
}

test "lsp tool D21: a pathless miss suggests close workspace names" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_failure(
        \\{"action":"definition","symbol":"alph"}
    , "lsp: no symbol \"alph\" in the project. Close names: alpha (a.fk:1). " ++
        "symbols query=<part of the name> searches it.");
}

test "lsp tool D22: a file miss offers close names and outline search" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_failure(
        \\{"action":"definition","path":"a.fk","symbol":"alphabet"}
    , "lsp: \"alphabet\" is not in a.fk. Close names: alpha (a.fk:1). Do not guess names: " ++
        "symbols path=a.fk lists its names, symbols query=<name> searches the project.");
}

test "lsp tool D22: a position past the file says which line is missing" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_failure(
        \\{"action":"definition","path":"a.fk","line":10}
    , "lsp: a.fk has no line 10");
}

test "lsp tool D23: hover also locates the definition on a different line" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_text(
        \\{"action":"hover","path":"a.fk","symbol":"beta"}
    , "fake hover at 1:2 init={\"probe\":7}\n(defined at a.fk:1)");
}

test "lsp tool D24: hover reports a moved position" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/a.fk", "fn alpha() {\n  beta()\n}\n");
    try fixture.expect_tool_text(
        \\{"action":"hover","path":"a.fk","line":2,"symbol":"alpha"}
    , "fake hover at 0:3 init={\"probe\":7}\n(\"alpha\" is on line 1 of a.fk, not 2)");
}

test "lsp tool D25: empty hover is not a tool error" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/empty.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"hover","path":"empty.fk","symbol":"alpha"}
    , "No hover information there.");
}

test "lsp tool D27: a changed declaration keeps the server position with a warning" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.use_cached_definition_server();
    try fixture.write("ws/stale.zig", SOURCE);
    const args =
        \\{"action":"definition","path":"stale.zig","symbol":"alpha"}
    ;
    const first = try fixture.call(args);
    try testing.expect(!first.failed);
    try fixture.write("ws/stale.zig", "fn alpha() void {\n  beta(alpha)\n}\n");
    try fixture.expect_tool_text(args, "stale.zig:1:4: fn alpha() void { (file changed; position may be stale)");
}

test "lsp tool D27: both outlines prove that the declaration moved" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.use_cached_definition_server();
    try fixture.write("ws/repaired.zig", SOURCE);
    const args =
        \\{"action":"definition","path":"repaired.zig","symbol":"alpha"}
    ;
    const first = try fixture.call(args);
    try testing.expect(!first.failed);
    try fixture.write("ws/repaired.zig", "\n" ++ SOURCE);
    try fixture.expect_tool_text(args, "repaired.zig:2:4: fn alpha() {\n      beta(alpha)\n    }");
}

test "lsp tool D27: a failed outline keeps the server position with a warning" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.use_cached_definition_server();
    try fixture.write("ws/broken_outline.zig", SOURCE);
    const args =
        \\{"action":"definition","path":"broken_outline.zig","symbol":"alpha"}
    ;
    const first = try fixture.call(args);
    try testing.expect(!first.failed);
    try fixture.write("ws/broken_outline.zig", "fn alpha() void {\n  beta(alpha)\n}\n");
    try fixture.expect_tool_text(args, "broken_outline.zig:1:4: fn alpha() void { (file changed; position may be stale)");
}

test "lsp tool D29: an unknown action names the allowed actions" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_failure(
        \\{"action":"rename","path":"a.fk"}
    , "lsp: action is definition, references, hover, symbols or diagnostics (not \"rename\")");
}

test "lsp tool D30: hover renders marked code with its language fence" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/markup.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"hover","path":"markup.fk","symbol":"alpha"}
    , "Signature:\n\n```zig\nfn alpha() void\n```");
}

test "lsp tool D30: blank marked code does not request a definition" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/blank_markup.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"hover","path":"blank_markup.fk","symbol":"beta"}
    , "```zig\n\n```");
    // The fake server exits if it receives a definition request for this file.
    try testing.expectEqual(@as(u32, 1), fixture.servers.count());
}

test "lsp tool E07: the server exits while the client waits for a reply" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const request =
        \\{"action":"definition","path":"c.fkc","symbol":"alpha"}
    ;
    try fixture.expect_tool_failure(request, "lsp: the server ended");
    try testing.expectEqual(0, fixture.client.sessions.items.len);
    // The server thread frees the slot after the client reports the crash.
    const poll_ms = 10;
    for (0..WAIT_MS_MAX / poll_ms) |_| {
        if (fixture.servers.count() == 0) break;
        try testing.io.sleep(.fromMilliseconds(poll_ms), .awake);
    }
    try testing.expectEqual(@as(u32, 0), fixture.servers.count());
    // A new server reads the request on the next call and exits again.
    try fixture.expect_tool_failure(request, "lsp: the server ended");
    try testing.expectEqual(0, fixture.client.sessions.items.len);
}

test "lsp tool E02: a rejected initialize stops startup" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try set_startup_fixture(&fixture, "reject_init");
    const expected = "lsp: failure-fixture did not start: initialize: fixture failure";
    try fixture.expect_tool_failure(
        \\{"action":"symbols","path":"init.fki"}
    , expected);
    try testing.expectEqual(0, fixture.client.sessions.items.len);
    try fixture.expect_tool_failure(
        \\{"action":"diagnostics","path":"init.fki"}
    , expected);
    try testing.expectEqual(0, fixture.client.sessions.items.len);
}

test "lsp tool E03: a failed initialized notification stops startup" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try set_startup_fixture(&fixture, "close_after_init");
    var exit_clock: ExitClock = .{ .fixture = &fixture, .phase = .initialize };
    fixture.client.options.clock = exit_clock.clock();
    try fixture.expect_tool_failure(
        \\{"action":"symbols","path":"init.fki"}
    , "lsp: the server ended (cannot send initialized notification)");
    try testing.expect(exit_clock.clean_exit);
    try testing.expectEqual(0, fixture.client.sessions.items.len);
}

test "lsp tool E04: the request write finds a closed server" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/closed.fke", SOURCE);
    var exit_clock: ExitClock = .{ .fixture = &fixture, .phase = .document_open };
    fixture.client.options.clock = exit_clock.clock();
    try fixture.expect_tool_failure(
        \\{"action":"symbols","path":"closed.fke"}
    , "lsp: the server ended");
    try testing.expect(exit_clock.clean_exit);
    try testing.expectEqual(0, fixture.client.sessions.items.len);
}

const ExitClock = struct {
    fixture: *Fixture,
    phase: enum { initialize, document_open },
    clean_exit: bool = false,
    waited: bool = false,

    fn clock(exit_clock: *ExitClock) @import("../clock.zig").Clock {
        return .{ .context = exit_clock, .vtable = &.{ .monotonic_ns = monotonic, .wall_ms = wall } };
    }

    fn monotonic(context: *anyopaque) u64 {
        const exit_clock: *ExitClock = @ptrCast(@alignCast(context));
        const fixture = exit_clock.fixture;
        if (!exit_clock.waited) exit_clock.wait_for_exit();
        return fixture.system.clock().monotonic_ns();
    }

    fn wait_for_exit(exit_clock: *ExitClock) void {
        const fixture = exit_clock.fixture;
        if (fixture.client.sessions.items.len != 1) return;
        const session = &fixture.client.sessions.items[0];
        switch (exit_clock.phase) {
            .initialize => fixture.tmp.dir.access(testing.io, "ws/init-response", .{}) catch return,
            .document_open => if (session.docs.items.len == 0) return,
        }
        // Confirm the exit after the expected frame and before the next write.
        exit_clock.waited = true;
        const end = fixture.servers.wait_end(session.id, .{ .duration = .{
            .raw = .fromMilliseconds(WAIT_MS_MAX),
            .clock = .awake,
        } }) orelse return;
        exit_clock.clean_exit = end == .exited and end.exited == 0;
    }

    fn wall(context: *anyopaque) i64 {
        const exit_clock: *ExitClock = @ptrCast(@alignCast(context));
        return exit_clock.fixture.system.clock().wall_ms();
    }
};

fn set_startup_fixture(fixture: *Fixture, mode: []const u8) !void {
    const arena = fixture.arena_state.allocator();
    const executable = try Io.Dir.cwd().realPathFileAlloc(testing.io, FAKE_LSP, arena);
    fixture.table = try languages.merge(arena, &.{try arena.print(
        \\[{{"id":"failure-fixture","extensions":[".fki"],"lsp":{{"command":[{f},{f}]}}}}]
    , .{ std.json.fmt(executable, .{}), std.json.fmt(mode, .{}) })});
    try fixture.write("ws/init.fki", SOURCE);
}

test "lsp tool E08: a silent server reports the method wait and is stopped" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{ .request_ns = std.time.ns_per_s });
    defer fixture.deinit();
    try fixture.expect_tool_failure(
        \\{"action":"references","path":"h.fkh","symbol":"alpha"}
    , "lsp: textDocument/references: no answer in 1 s");
    try testing.expectEqual(@as(u32, 0), fixture.client.sessions.items.len);
}

test "lsp tool E11: no matching server lists the configured inventory and suggests grep" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const fake = std.json.fmt(try Io.Dir.cwd().realPathFileAlloc(testing.io, FAKE_LSP, arena), .{});
    const settings = try arena.print(
        \\ [{{"id":"route-alias","extensions":[".alt"],"lsp":{{"id":"ready"}}}},
        \\  {{"id":"route-ready","extensions":[".fk"],"lsp":{{"id":"ready","command":[{f},"serve"]}}}},
        \\  {{"id":"route-missing","files":["Marker"],"lsp":{{"id":"missing","command":["missing-e11"]}}}},
        \\  {{"id":"route-off","extensions":[".off"],"lsp":{{"id":"off","enabled":false,"command":[{f},"serve"]}}}},
        \\  {{"id":"go","lsp":null}},{{"id":"rust","lsp":null}},{{"id":"javascript","lsp":null}},
        \\  {{"id":"python","lsp":null}},{{"id":"odin","lsp":null}},{{"id":"c","lsp":null}},
        \\  {{"id":"swift","lsp":null}}]
    , .{ fake, fake });
    var stack = layers.empty_stack();
    stack.set(.session, .{ .members = &.{.{ .key = languages.KEY, .value = settings }} });
    fixture.table = try languages.of_stack(arena, &stack);
    fixture.client.options.path_env = "";
    try fixture.write("ws/sub/a.txt", "plain text\n");
    const home = std.fs.path.dirname(fixture.workspace).?;
    try fixture.expect_tool_failure(
        \\{"action":"hover","path":"sub/a.txt","line":1}
    , try arena.print(
        "lsp: no language server for a.txt (servers: ready (*.alt *.fk), missing (Marker) not installed; " ++
            "Settings → Code checks, {s}/.ymir/checks.json). grep pattern=<name> path=sub/a.txt finds names.",
        .{home},
    ));
    try testing.expectEqual(0, fixture.servers.count());
}

test "lsp tool: the first answer of a session names the servers once" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const program = try Io.Dir.cwd().realPathFileAlloc(testing.io, FAKE_LSP, arena);
    const fake = std.json.fmt(program, .{});
    const settings = try arena.print(
        \\ [{{"id":"route-alias","extensions":[".alt"],"lsp":{{"id":"ready"}}}},
        \\  {{"id":"route-ready","extensions":[".fk",".fk2"],
        \\    "lsp":{{"id":"ready","command":[{f},"serve"]}}}},
        \\  {{"id":"route-missing","extensions":[".miss"],
        \\    "lsp":{{"id":"missing","command":["missing-a"]}}}},
        \\  {{"id":"route-off","extensions":[".off"],
        \\    "lsp":{{"id":"off","enabled":false,"command":[{f}]}}}},
        \\  {{"id":"route-files","files":["Marker"],"lsp":{{"id":"no-pattern","command":[{f}]}}}},
        \\  {{"id":"go","lsp":null}},{{"id":"rust","lsp":null}},{{"id":"javascript","lsp":null}},
        \\  {{"id":"python","lsp":null}},{{"id":"odin","lsp":null}},{{"id":"c","lsp":null}},
        \\  {{"id":"swift","lsp":null}}]
    , .{ fake, fake, fake });
    var stack = layers.empty_stack();
    stack.set(.session, .{ .members = &.{.{ .key = languages.KEY, .value = settings }} });
    fixture.table = try languages.of_stack(arena, &stack);
    fixture.client.introduced.store(false, .release);
    try fixture.write("ws/sub/a.txt", "plain text\n");
    const first = try fixture.call(
        \\{"action":"hover","path":"sub/a.txt","line":1}
    );
    try testing.expect(first.failed);
    try testing.expect(std.mem.endsWith(
        u8,
        first.text,
        " finds names.\n(servers: ready *.alt; not installed: missing)",
    ));
    const second = try fixture.call(
        \\{"action":"hover","path":"sub/a.txt","line":1}
    );
    try testing.expect(std.mem.endsWith(u8, second.text, " finds names."));
}

test "lsp tool E17: no installed candidate reports missing and skipped servers before launch" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const fake = std.json.fmt(try Io.Dir.cwd().realPathFileAlloc(testing.io, FAKE_LSP, arena), .{});
    const settings = try arena.print(
        \\ [{{"id":"route-skipped","extensions":[".skip",".mix"],"lsp":{{"id":"skipped-a",
        \\   "skip":["inner","sub"],"command":[{f},"serve"],"init":{{"pick":17}}}}}},
        \\  {{"id":"route-missing-a","extensions":[".miss",".mix",".lua"],"lsp":{{"id":"missing-a",
        \\   "command":["missing-e17-a"]}}}},
        \\  {{"id":"route-skip-alias","extensions":[".skip",".mix"],"lsp":{{"id":"skipped-b"}}}},
        \\  {{"id":"route-skip-owner","lsp":{{"id":"skipped-b","skip":["inner"],"command":["missing-e17-b"]}}}},
        \\  {{"id":"route-missing-b","extensions":[".miss",".mix"],"lsp":{{"id":"missing-b",
        \\   "command":["missing-e17-c"]}}}}]
    , .{fake});
    var stack = layers.empty_stack();
    stack.set(.session, .{ .members = &.{.{ .key = languages.KEY, .value = settings }} });
    fixture.table = try languages.of_stack(arena, &stack);
    fixture.client.options.path_env = "";
    try fixture.tmp.dir.createDirPath(testing.io, "ws/sub/inner");
    try fixture.write("ws/sub/inner/a.miss", SOURCE);
    try fixture.write("ws/sub/inner/b.skip", SOURCE);
    try fixture.write("ws/sub/inner/c.mix", SOURCE);
    const home = std.fs.path.dirname(fixture.workspace).?;
    const hint = ". Install one, or add another in {s}/.ymir/checks.json: " ++
        "{{\"servers\": [{{\"id\": \"<name>\", \"include\": [\"*{s}\"], \"command\": [\"<program>\"]}}]}}.";
    const missing = "missing-a (missing-e17-a not found on PATH), missing-b (missing-e17-c not found on PATH)";
    const skipped = "skipped-a skips sub/, skipped-b skips inner/";
    try fixture.expect_tool_failure(
        \\{"action":"hover","path":"sub/inner/a.miss","line":1}
    , try arena.print("lsp: no language server for a.miss: " ++ missing ++ hint, .{ home, ".miss" }));
    try testing.expectEqual(0, fixture.servers.count());
    try fixture.expect_tool_failure(
        \\{"action":"references","path":"sub/inner/b.skip","symbol":"alpha"}
    , try arena.print("lsp: no language server for b.skip: " ++ skipped ++ hint, .{ home, ".skip" }));
    try testing.expectEqual(0, fixture.servers.count());
    const mixed = try arena.print(
        "lsp: no language server for c.mix: " ++ missing ++ ", " ++ skipped ++ hint,
        .{ home, ".mix" },
    );
    try fixture.expect_tool_failure(
        \\{"action":"symbols","path":"sub/inner/c.mix","query":"alpha"}
    , mixed);
    try testing.expectEqual(0, fixture.servers.count());
    try fixture.expect_tool_text(
        \\{"action":"definition","path":"m.lua","symbol":"alpha"}
    , "(no language server for m.lua: declarations found by line)\n" ++
        "m.lua:1: local function alpha()\n      return beta(alpha)\n    end");
    try fixture.expect_tool_failure(
        \\{"action":"definition","path":"m.lua","symbol":"unmatched"}
    , try arena.print("lsp: no language server for m.lua: missing-a (missing-e17-a not found on PATH)" ++
        hint, .{ home, ".lua" }));
    try testing.expectEqual(0, fixture.servers.count());
    try fixture.expect_tool_text(
        \\{"action":"hover","path":"sub/inner/c.mix","line":1,"column":4,"server":"skipped-a"}
    , "fake hover at 0:3 init={\"pick\":17}");
    try testing.expectEqual(1, fixture.servers.count());
    try fixture.expect_tool_failure(
        \\{"action":"hover","path":"sub/inner/c.mix","line":1,"column":4}
    , mixed);
}

test "lsp tool E13-E15: explicit server selection uses the settings table" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const executable = try Io.Dir.cwd().realPathFileAlloc(testing.io, FAKE_LSP, arena);
    const fake = std.json.fmt(executable, .{});
    const settings = try arena.print(
        \\ [{{"id":"fake","extensions":[".fk"],"lsp":{{"id":"primary","command":[{f},"serve"]}}}},
        \\  {{"id":"alternate","extensions":[".alt"],"lsp":{{"id":"other","command":[{f},"serve"],"init":{{"pick":2}}}}}},
        \\  {{"id":"disabled","lsp":{{"id":"off","enabled":false,"command":[{f},"serve"]}}}},
        \\  {{"id":"empty-command","lsp":{{"id":"no-command","command":[]}}}},
        \\  {{"id":"missing","lsp":{{"id":"not-installed","command":["ymir-no-such-language-server"]}}}}]
    , .{ fake, fake, fake });
    var stack = layers.empty_stack();
    stack.set(.session, .{ .members = &.{.{ .key = languages.KEY, .value = settings }} });
    fixture.table = try languages.of_stack(arena, &stack);
    fixture.client.options.path_env = "";

    const home = std.fs.path.dirname(fixture.workspace).?;
    try fixture.expect_tool_failure(
        \\{"action":"hover","path":"a.fk","line":1,"column":4,"server":"off"}
    , try arena.print(
        "lsp: server \"off\" is disabled in the settings (\"enabled\": true in {s}/.ymir/checks.json turns it on)",
        .{home},
    ));
    try fixture.expect_tool_failure(
        \\{"action":"hover","path":"a.fk","line":1,"column":4,"server":"no-command"}
    , try arena.print(
        "lsp: server \"no-command\" is disabled in the settings " ++
            "(\"enabled\": true in {s}/.ymir/checks.json turns it on)",
        .{home},
    ));
    try fixture.expect_tool_failure(
        \\{"action":"hover","path":"a.fk","line":1,"column":4,"server":"not-installed"}
    , "lsp: server \"not-installed\" is not installed (ymir-no-such-language-server not found on PATH)");
    try fixture.expect_tool_failure(
        \\{"action":"symbols","path":"a.fk","query":"alpha","server":"unknown"}
    , "lsp: no server \"unknown\" (servers: primary, other, not-installed, " ++
        "gopls, rust-analyzer, typescript, pyright, ols, clangd, sourcekit-lsp)");
    try fixture.expect_tool_text(
        \\{"action":"hover","path":"a.fk","line":1,"column":4,"server":"other"}
    , "fake hover at 0:3 init={\"pick\":2}");
    try fixture.expect_tool_text(
        \\{"action":"hover","path":"a.fk","line":1,"column":4}
    , "fake hover at 0:3 init=null");
}

test "lsp tool E16: equal markers ask for a choice and remember it per session and extension" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const executable = try Io.Dir.cwd().realPathFileAlloc(testing.io, FAKE_LSP, arena);
    const fake = std.json.fmt(executable, .{});
    const settings = try arena.print(
        \\ [{{"id":"route-a","extensions":[".fk",".alt"],"lsp":{{"id":"first","markers":["first.json"],
        \\   "command":[{f},"serve"],"init":{{"pick":1}}}}}},
        \\  {{"id":"route-b","extensions":[".fk",".alt"],"lsp":{{"id":"second","markers":["second.json"],
        \\   "command":[{f},"serve"],"init":{{"pick":2}}}}}}]
    , .{ fake, fake });
    var stack = layers.empty_stack();
    stack.set(.session, .{ .members = &.{.{ .key = languages.KEY, .value = settings }} });
    fixture.table = try languages.of_stack(arena, &stack);

    try fixture.write("ws/sub/a.fk", SOURCE);
    try fixture.write("ws/sub/second.json", "{}");
    try fixture.write("ws/second.json", "{}");
    try fixture.write("ws/first.json", "{}");
    const implicit =
        \\{"action":"hover","path":"sub/a.fk","line":1,"column":4}
    ;
    // The second candidate wins while its marker is nearer than the first candidate's.
    try fixture.expect_tool_text(implicit, "fake hover at 0:3 init={\"pick\":2}");
    try fixture.write("ws/sub/first.json", "{}");
    const home = std.fs.path.dirname(fixture.workspace).?;
    const ambiguity = "lsp: 2 servers take {s} with equally near root markers: first, second. " ++
        "Name one: lsp{{..., server=\"first\"}} (kept for *{s} this session), " ++
        "or set \"enabled\": false for the other in {s}/.ymir/checks.json.";
    const tied_fk = try arena.print(ambiguity, .{ "a.fk", ".fk", home });
    try fixture.expect_tool_failure(implicit, tied_fk);
    try fixture.expect_tool_failure(
        \\{"action":"symbols","query":"alpha"}
    , try arena.print(ambiguity, .{ "x.fk", ".fk", home }));

    try fixture.expect_tool_text(
        \\{"action":"hover","path":"sub/a.fk","line":1,"column":4,"server":"second"}
    , "fake hover at 0:3 init={\"pick\":2}");
    try fixture.expect_tool_text(
        \\{"action":"hover","path":"sub/b.fk","line":1,"column":4}
    , "fake hover at 0:3 init={\"pick\":2}");
    try fixture.write("ws/sub/a.alt", SOURCE);
    try fixture.expect_tool_failure(
        \\{"action":"hover","path":"sub/a.alt","line":1,"column":4}
    , try arena.print(ambiguity, .{ "a.alt", ".alt", home }));

    // A second session sees the same files and settings, but not the first session's choice.
    var other_client: Client = .init(fixture.client.options);
    defer other_client.deinit();
    // The servers line depends on the host PATH; its own test covers it.
    other_client.introduced.store(true, .release);
    var other_tool: tool_module.LspTool = .{ .client = &other_client, .table = &fixture.table };
    const answer = try other_tool.call(arena, implicit, false);
    try testing.expect(answer.failed);
    try testing.expectEqualStrings(tied_fk, answer.text);
}

test "lsp tool E08: a slow write does not shorten the reply wait" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{ .request_ns = 1200 * std.time.ns_per_ms });
    defer fixture.deinit();
    try fixture.write("ws/slow.fkw", SOURCE);
    const args = try wide_workspace_args(&fixture, "slow.fkw");
    // The two 800 ms waits exceed one 1200 ms window, but each phase fits.
    try fixture.expect_tool_text(args, "alpha (function) a.fk:1: fn alpha() {");
}

test "lsp tool E30: a full descriptor table reports pipe failed" {
    // skip: requires macOS or Linux.
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const args =
        \\{"action":"symbols","path":"a.fk"}
    ;

    const result = limited: {
        // Leave one slot for path lookups. The real socket pair needs two.
        const FD_MAX = 64;
        var original: std.c.rlimit = undefined;
        try testing.expectEqual(0, std.c.getrlimit(.NOFILE, &original));
        const limit: std.c.rlimit = .{ .cur = @min(original.cur, FD_MAX), .max = original.max };
        try testing.expectEqual(0, std.c.setrlimit(.NOFILE, &limit));
        defer if (std.c.setrlimit(.NOFILE, &original) != 0) @panic("cannot restore descriptor limit");

        var buffer: [FD_MAX]std.c.fd_t = undefined;
        var descriptors: std.ArrayList(std.c.fd_t) = .initBuffer(&buffer);
        defer for (descriptors.items) |fd| {
            _ = std.c.close(fd);
        };
        for (0..FD_MAX) |_| {
            const fd = std.c.fcntl(fixture.tmp.dir.handle, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
            if (fd >= 0) {
                descriptors.appendAssumeCapacity(fd);
                continue;
            }
            try testing.expectEqual(.MFILE, std.posix.errno(fd));
            break;
        }
        const last = descriptors.pop() orelse return error.TestUnexpectedResult;
        try testing.expectEqual(0, std.c.close(last));
        break :limited try fixture.call(args);
    };
    try testing.expect(result.failed);
    try testing.expectEqualStrings("lsp: pipe failed", result.text);
    try testing.expectEqual(0, fixture.client.sessions.items.len);
    const recovered = try fixture.call(args);
    try testing.expect(!recovered.failed);
    try expect_contains(recovered.text, "alpha (function)");
}

test "lsp tool E33: the spawn error names the configured command and status" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const missing = try arena.print("{s}/missing-interpreter", .{fixture.workspace});
    const program = try arena.print("{s}/bad-server", .{fixture.workspace});
    try fixture.write("ws/bad-server", try arena.print("#!{s}\n", .{missing}));
    try fixture.tmp.dir.setFilePermissions(testing.io, "ws/bad-server", .fromMode(0o755), .{});
    const settings = try arena.print(
        \\[{{"id":"broken","extensions":[".fk"],"lsp":{{"command":[{f}]}}}}]
    , .{std.json.fmt(program, .{})});
    fixture.table = try languages.merge(arena, &.{settings});
    try fixture.expect_tool_failure(
        \\{"action":"symbols","path":"a.fk","server":"broken"}
    , try arena.print("lsp: cannot start {s}: ENOENT", .{program}));
    try testing.expectEqual(0, fixture.client.sessions.items.len);
}

test "lsp tool E34: a server that stops reading reaches the write deadline" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    fixture.client.options.write_ns = 300 * std.time.ns_per_ms;
    try fixture.write("ws/blocked.fkb", SOURCE);
    const args = try wide_workspace_args(&fixture, "blocked.fkb");
    try fixture.expect_tool_failure(args, "lsp: language server write deadline reached");
    try testing.expectEqual(@as(u32, 0), fixture.client.sessions.items.len);
}

fn wide_workspace_args(fixture: *Fixture, path: []const u8) ![]const u8 {
    const arena = fixture.arena_state.allocator();
    // This request cannot fit in the socket buffer while the server is not reading.
    const search_text = try arena.alloc(u8, 2 * 1024 * 1024);
    @memset(search_text, 'a');
    return arena.print(
        \\{{"action":"symbols","path":{f},"query":{f}}}
    , .{ std.json.fmt(path, .{}), std.json.fmt(search_text, .{}) });
}

test "lsp client: the timeouts and diagnostics waits of the doc, and no idle timer" {
    const options: client_module.Options = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .clock = undefined,
        .servers = undefined,
        .admission = undefined,
        .workspace = "/",
        .path_env = "",
    };
    try testing.expectEqual(60 * std.time.ns_per_s, options.init_ns);
    try testing.expectEqual(20 * std.time.ns_per_s, options.request_ns);
    try testing.expectEqual(3 * std.time.ns_per_s, options.push_ns);
    try testing.expectEqual(300 * std.time.ns_per_ms, options.settle_ns);
    try testing.expectEqual(5 * std.time.ns_per_s, options.pull_ns);
    // A server lives until the session's agent closes: the servers have no idle setting.
    try testing.expect(!@hasField(Servers.Options, "idle_ns"));
}

test "lsp tool E05: malformed JSON is not an empty answer" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/bad_json.fk", SOURCE);
    try fixture.expect_tool_failure(
        \\{"action":"definition","path":"bad_json.fk","symbol":"alpha"}
    , "lsp: a reply that is not JSON");
}

test "lsp tool E06: a matching reply without result or error is rejected" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/missing_result.fk", SOURCE);
    try fixture.expect_tool_failure(
        \\{"action":"definition","path":"missing_result.fk","symbol":"alpha"}
    , "lsp: a reply without a result or error");
}

test "lsp tool E35: a server error names the method and its message" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/rpc_error.fk", SOURCE);
    try fixture.expect_tool_failure(
        \\{"action":"definition","path":"rpc_error.fk","symbol":"alpha"}
    , "lsp: textDocument/definition: server rejected the request");
}

test "lsp tool E10: diagnostics without a path ask for a file" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.expect_tool_failure(
        \\{"action":"diagnostics"}
    , "lsp: diagnostics takes path (a file)");
}

test "lsp tool E12: navigation reports failed document sync" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // A full socket cannot accept this document after the server stops reading.
    const source = try arena.alloc(u8, 2 * 1024 * 1024);
    @memset(source, ' ');
    try fixture.write("ws/open.fkd", source);
    const expected = "lsp: fake-drop-open did not take open.fkd " ++
        "(the server stopped or is busy; it restarts on the next call). read path=open.fkd works meanwhile.";
    try fixture.expect_tool_failure(
        \\{"action":"symbols","path":"open.fkd"}
    , expected);
    try testing.expectEqual(0, fixture.client.sessions.items.len);
    try fixture.expect_tool_failure(
        \\{"action":"references","path":"open.fkd","symbol":"missing"}
    , expected);
    try testing.expectEqual(0, fixture.client.sessions.items.len);
}

test "lsp tool E18: diagnostics report failed document sync" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    // The write must be larger than the socket buffer, so closing the child is observable.
    const source = try arena.alloc(u8, 2 * 1024 * 1024);
    @memset(source, ' ');
    try fixture.write("ws/open.fkd", source);
    try fixture.expect_tool_failure(
        \\{"action":"diagnostics","path":"open.fkd"}
    , try arena.print("lsp fake-drop-open: fake-drop-open did not take {s}/open.fkd", .{fixture.workspace}));
}

test "lsp tool E21: a server that ends before publishing is a failure" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/ends.fke", SOURCE);
    try fixture.expect_tool_failure(
        \\{"action":"diagnostics","path":"ends.fke"}
    , "lsp fake-end-on-open: the server ended");
}

test "lsp tool E19: a change without a publish keeps the last diagnostics" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var clock: FakeClock = .{};
    fixture.client.options.clock = clock.clock();
    fixture.client.options.push_ns = 200 * std.time.ns_per_ms;
    fixture.client.options.settle_ns = 0;
    try fixture.write("ws/old.fk", SOURCE);
    const first = try fixture.call(
        \\{"action":"diagnostics","path":"old.fk"}
    );
    try testing.expect(!first.failed);
    try fixture.write("ws/old.fk", SOURCE ++ "\n");
    try fixture.expect_tool_text(
        \\{"action":"diagnostics","path":"old.fk"}
    , "lsp fake-lsp: 0 errors, 1 warnings, 0 other (push; the last published, none newer in 0.2 s, 0.0 s)\nold.fk:2:3: warning: fake warning v1");
}

test "lsp tool E20: the no-publish mode states the wait" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var clock: FakeClock = .{};
    fixture.client.options.clock = clock.clock();
    fixture.client.options.push_ns = 200 * std.time.ns_per_ms;
    fixture.client.options.settle_ns = 0;
    try fixture.write("ws/quiet.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"diagnostics","path":"quiet.fk"}
    , "lsp fake-lsp: no diagnostics of quiet.fk (push; none published in 0.2 s, 0.0 s; not a clean result)");
}

test "lsp tool E22: a failed pull and no push cannot be a clean result" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var clock: FakeClock = .{};
    fixture.client.options.clock = clock.clock();
    fixture.client.options.push_ns = 200 * std.time.ns_per_ms;
    fixture.client.options.settle_ns = 0;
    try fixture.write("ws/quiet.fkf", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"diagnostics","path":"quiet.fkf"}
    , "lsp fake-pull-fail: no diagnostics of quiet.fkf (push; none published in 0.2 s, 0.0 s; not a clean result)");
}

test "lsp tool E23: an empty publish reports no problems" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var clock: FakeClock = .{};
    fixture.client.options.clock = clock.clock();
    fixture.client.options.push_ns = 200 * std.time.ns_per_ms;
    fixture.client.options.settle_ns = 0;
    try fixture.write("ws/clean.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"diagnostics","path":"clean.fk"}
    , "lsp fake-lsp: no problems in clean.fk (push, 0.0 s)");
}

test "lsp tool E24: the headline counts all severities and sorts errors first" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var clock: FakeClock = .{};
    fixture.client.options.clock = clock.clock();
    fixture.client.options.push_ns = 200 * std.time.ns_per_ms;
    fixture.client.options.settle_ns = 0;
    try fixture.write("ws/mixed_diags.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"diagnostics","path":"mixed_diags.fk"}
    , "lsp fake-lsp: 1 errors, 1 warnings, 2 other (push, 0.0 s)\n" ++
        "mixed_diags.fk:3:1: error: error text\n" ++
        "mixed_diags.fk:4:1: warning: warning text\n" ++
        "mixed_diags.fk:1:1: hint: hint text\n" ++
        "mixed_diags.fk:2:1: info: info text");
}

test "lsp tool E25: diagnostics list fifty entries and count the rest" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var clock: FakeClock = .{};
    fixture.client.options.clock = clock.clock();
    fixture.client.options.push_ns = 200 * std.time.ns_per_ms;
    fixture.client.options.settle_ns = 0;
    try fixture.write("ws/many_diags.fk", SOURCE);
    try fixture.expect_tool_text(
        \\{"action":"diagnostics","path":"many_diags.fk"}
    , try std.mem.concat(fixture.arena_state.allocator(), u8, &.{
        "lsp fake-lsp: 51 errors, 0 warnings, 0 other (push, 0.0 s)\n",
        try repeated_text(&fixture, "many_diags.fk:1:1: error: same message\n", 50, "… 1 more"),
    }));
}

test "lsp tool E26: a diagnostic row keeps the protocol column and the first message line" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var clock: FakeClock = .{};
    fixture.client.options.clock = clock.clock();
    fixture.client.options.push_ns = 200 * std.time.ns_per_ms;
    fixture.client.options.settle_ns = 0;
    try fixture.write("ws/utf16_diag.fk", "éé alpha\n");
    try fixture.expect_tool_text(
        \\{"action":"diagnostics","path":"utf16_diag.fk"}
    , "lsp fake-lsp: 0 errors, 1 warnings, 0 other (push, 0.0 s)\nutf16_diag.fk:1:3: warning: first line");
}

test "lsp client: a push answer waits until no newer publish comes for the settle time" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const answer = try fixture.ask(.{ .kind = .diagnostics, .path = "s.fks" });
    try expect_contains(answer.text, "s.fks:2:3: warning: fake warning settled");
}

test "lsp client: a pull server is asked; a failed pull falls back to push" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const pulled = try fixture.ask(.{ .kind = .diagnostics, .path = "p.fkp" });
    try expect_contains(pulled.text, "p.fkp:1:4: error: fake pull");
    const pushed = try fixture.ask(.{ .kind = .diagnostics, .path = "f.fkf" });
    try expect_contains(pushed.text, "f.fkf:2:3: warning: fake warning v1");
}

test "lsp client: a missing server says why in one line, and the line finder answers" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const answer = try fixture.ask(.{ .kind = .definition, .path = "m.lua", .symbol = "alpha" });
    try testing.expectEqual(client_module.Source.finder, answer.source);
    try expect_contains(answer.reason, "lsp: no language server for m.lua: lua-missing " ++
        "(ymir-no-such-language-server not found on PATH). Install one");
    try testing.expectEqual(@as(u32, 1), answer.items[0].line);
}

/// A catalog with no tools: the lsp catalog adds the only one.
const EmptyCatalog = struct {
    const VTABLE: catalog_module.Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn catalog(empty: *EmptyCatalog) catalog_module.Catalog {
        return .{ .context = empty, .vtable = &VTABLE };
    }

    fn list(_: *anyopaque) []const catalog_module.Tool {
        return &.{};
    }

    fn start(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: catalog_module.StartOptions,
        _: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        return error.UnknownTool;
    }

    fn wait(
        _: *anyopaque,
        _: catalog_module.CallId,
        _: std.mem.Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        unreachable;
    }
};

test "lsp tool: codemode calls lsp{} and tools.lsp through the lsp catalog; a bad action fails" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var lsp_tool: tool_module.LspTool = .{ .client = &fixture.client, .table = &fixture.table };
    var empty: EmptyCatalog = .{};
    var lsp_catalog = try tool_module.LspCatalog.init(
        testing.allocator,
        empty.catalog(),
        &lsp_tool,
    );
    defer lsp_catalog.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    const result =
        try codemode.run(testing.allocator, fixture.arena_state.allocator(), lsp_catalog.catalog(),
            \\local r = lsp{action="references", path="a.fk", symbol="alpha"}
            \\text(r.source .. " " .. #r.items .. " " .. r.items[2].line .. ":" .. r.items[2].column)
            \\text(tools.lsp{action="symbols", path="a.fk"})
            \\local ok, err = pcall(lsp, {action="rename", path="a.fk"})
            \\text(tostring(ok) .. " " .. tostring(err))
        , .{ .stop = &stop });
    try testing.expect(!result.failed);
    try expect_contains(result.text, "server 2 2:8\n");
    try expect_contains(result.text, "alpha (function) :1-3");
    try expect_contains(result.text, "]:4: lsp: action is definition, references, hover, symbols or diagnostics (not \"rename\")");
}

/// codemode over the production check catalog, over the lsp catalog of the fixture's client.
fn run_check_script(fixture: *Fixture, script: []const u8) !codemode.Result {
    var lsp_tool: tool_module.LspTool = .{ .client = &fixture.client, .table = &fixture.table };
    var empty: EmptyCatalog = .{};
    var lsp_catalog = try tool_module.LspCatalog.init(
        testing.allocator,
        empty.catalog(),
        &lsp_tool,
    );
    defer lsp_catalog.deinit();
    const config: checks_config.Config = .{};
    var check: Check = .{
        .io = testing.io,
        .clock = fixture.system.clock(),
        .root = fixture.workspace,
        .env = &.{"PATH=/usr/bin:/bin"},
        .path_env = "/usr/bin:/bin",
        .guard = PLAIN,
        .gate = .none,
        .checks = &config,
        .lsp_tool = &lsp_tool,
    };
    var check_catalog = try CheckCatalog.init(
        testing.allocator,
        lsp_catalog.catalog(),
        &check,
        &fixture.admission,
    );
    defer check_catalog.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    return codemode.run(
        testing.allocator,
        fixture.arena_state.allocator(),
        check_catalog.catalog(),
        script,
        .{
            .stop = &stop,
            .io = testing.io,
            .root = fixture.workspace,
            .checks = .{ .io = testing.io },
        },
    );
}

/// `text` with each duration before " s)" or " s;" as "S": the waits vary per run.
fn without_seconds(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        const at = std.mem.findPos(u8, text, index, " s") orelse break;
        var start = at;
        while (start > index and (std.ascii.isDigit(text[start - 1]) or text[start - 1] == '.'))
            start -= 1;
        const unit_end = at + " s".len;
        const closed = unit_end < text.len and (text[unit_end] == ')' or text[unit_end] == ';');
        if (start < at and closed) {
            try out.appendSlice(arena, text[index..start]);
            try out.append(arena, 'S');
        } else try out.appendSlice(arena, text[index..at]);
        try out.appendSlice(arena, " s");
        index = unit_end;
    }
    try out.appendSlice(arena, text[index..]);
    return out.items;
}

/// The script's text with the durations as "S".
fn check_text(fixture: *Fixture, script: []const u8) ![]const u8 {
    const result = try run_check_script(fixture, script);
    try testing.expect(!result.failed);
    return without_seconds(fixture.arena_state.allocator(), result.text);
}

test "lsp check: check{} reports a push server's diagnostics of a file no checker covers" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const text = try check_text(&fixture,
        \\local ok, report, items = check{paths={"a.fk"}, expect="any"}
        \\text(tostring(ok) .. " " .. #items .. " " .. items[1].severity)
        \\text(report)
    );
    try testing.expectEqualStrings("false 1 warning\n" ++
        "no check for: a.fk (Settings → Code checks, ~/.ymir/checks.json)\n" ++
        "lsp fake-lsp: 0 errors, 1 warnings, 0 other (push, S s)\n" ++
        "a.fk:2:3: warning: fake warning v1\n\nSource at the failures:\na.fk:1-3\n" ++
        "     1\tfn alpha() {\n     2\t  beta(alpha)\n     3\t}", text);
}

/// A gate that denies each bash call as a policy deny on its command does; it keeps the args.
const DenyCommands = struct {
    args: []const u8 = "",

    fn check(context: ?*anyopaque, call: seam.ToolCall) seam.GateResult {
        const gate: *DenyCommands = @ptrCast(@alignCast(context.?));
        if (!std.mem.eql(u8, call.name, "bash")) return .allow;
        gate.args = call.args;
        return .{ .deny = "Blocked by rule deny exec true *" };
    }
};

test "check: the gate checks the checker command as a bash call; its deny names the rule" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const checks_file = try std.fs.path.join(arena, &.{ fixture.workspace, "checks.json" });
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = checks_file, .data =
        \\{"checks":[{"id":"fk-true","include":["*.fk"],"run":["true","{file}"]}]}
    });
    var lsp_tool: tool_module.LspTool = .{ .client = &fixture.client, .table = &fixture.table };
    const config: checks_config.Config = .{ .files = &.{checks_file} };
    var gate: DenyCommands = .{};
    var check: Check = .{
        .io = testing.io,
        .clock = fixture.system.clock(),
        .root = fixture.workspace,
        .env = &.{"PATH=/usr/bin:/bin"},
        .path_env = "/usr/bin:/bin",
        .guard = PLAIN,
        .gate = .{ .context = &gate, .check_fn = DenyCommands.check },
        .checks = &config,
        .lsp_tool = &lsp_tool,
    };
    var stop: std.atomic.Value(bool) = .init(false);
    const result = try check.call(
        arena,
        "{\"paths\":[\"a.fk\"]}",
        false,
        &stop,
        &fixture.admission,
    );
    const file = try std.fs.path.join(arena, &.{ fixture.workspace, "a.fk" });
    try testing.expectEqualStrings(try arena.print(
        "{{\"command\":\"true {s}\",\"dir\":\"{s}\"}}",
        .{ file, fixture.workspace },
    ), gate.args);
    try testing.expect(result.failed);
    try expect_contains(result.text, try arena.print(
        "fk-true .: did not run: Blocked by rule deny exec true *\n  command: true {s}",
        .{file},
    ));
}

test "lsp check: check{} asks a pull server; a failed pull falls back to the push" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const text = try check_text(&fixture,
        \\local ok, report = check{paths={"p.fkp", "f.fkf"}, expect="any"}
        \\text(tostring(ok))
        \\text(report)
    );
    try expect_contains(text, "false\n" ++
        "no check for: p.fkp, f.fkf (Settings → Code checks, ~/.ymir/checks.json)\n" ++
        "lsp fake-pull: 1 errors, 0 warnings, 0 other (pull, S s)\n" ++
        "p.fkp:1:4: error: fake pull\n" ++
        "lsp fake-pull-fail: 0 errors, 1 warnings, 0 other (push, S s)\n" ++
        "f.fkf:2:3: warning: fake warning v1\n\nSource at the failures:\np.fkp:1-3\n");
}

test "lsp check: a missing server adds no lsp line and the file stays uncovered" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const text = try check_text(&fixture,
        \\local ok, report = check{paths={"m.lua"}}
        \\text(tostring(ok))
        \\text(report)
    );
    try testing.expectEqualStrings("true\n" ++
        "no check for: m.lua (Settings → Code checks, ~/.ymir/checks.json)", text);
    try testing.expectEqual(@as(u32, 0), fixture.servers.count());
}

test "lsp check: a file outside the workspace gets the diagnostics of its server" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    try fixture.tmp.dir.createDirPath(testing.io, "out");
    try fixture.write("out/a.fk", SOURCE);
    const outside = try std.fs.path.join(
        arena,
        &.{ std.fs.path.dirname(fixture.workspace).?, "out", "a.fk" },
    );
    try testing.expectEqualStrings(
        "fake-lsp",
        (try fixture.client.server_of(arena, &fixture.table, outside)).?,
    );
    const text = try check_text(&fixture,
        \\local ok, report = check{paths={"../out/a.fk"}, expect="any"}
        \\text(tostring(ok))
        \\text(report)
    );
    try testing.expectEqualStrings(try arena.print("false\n" ++
        "no check for: {s} (Settings → Code checks, ~/.ymir/checks.json)\n" ++
        "lsp fake-lsp: 0 errors, 1 warnings, 0 other (push, S s)\n" ++
        "{s}:2:3: warning: fake warning v1", .{ outside, outside }), text);
    try testing.expectEqual(@as(u32, 1), fixture.servers.count());
}

test "lsp tool: a file outside the workspace is navigated with its server" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "out");
    try fixture.write("out/a.fk", SOURCE);
    const text = try check_text(&fixture,
        \\text(tools.lsp{action="symbols", path="../out/a.fk"})
    );
    try expect_contains(text, "alpha (function) :1-3");
    try testing.expect(std.mem.find(u8, text, "outside the workspace") == null);
    try testing.expectEqual(@as(u32, 1), fixture.servers.count());
}

test "lsp check: two marker roots start two servers, one per server id and root" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    try fixture.write("ws/fake.json", "{}");
    const text = try check_text(&fixture,
        \\local ok, report = check{paths={"a.fk", "sub/b.fk"}, expect="any"}
        \\text(report)
        \\ok, report = check{paths={"a.fk", "sub/b.fk"}, expect="any"}
    );
    try testing.expectEqualStrings(
        "no check for: a.fk, sub/b.fk (Settings → Code checks, ~/.ymir/checks.json)\n" ++
            "lsp fake-lsp: 0 errors, 1 warnings, 0 other (push, S s)\n" ++
            "a.fk:2:3: warning: fake warning v1\n" ++
            "lsp fake-lsp: 0 errors, 1 warnings, 0 other (push, S s)\n" ++
            "sub/b.fk:2:3: warning: fake warning v1\n\nSource at the failures:\na.fk:1-3\n" ++
            "     1\tfn alpha() {\n     2\t  beta(alpha)\n     3\t}\nsub/b.fk:1-3\n" ++
            "     1\tfn alpha() {\n     2\t  beta(alpha)\n     3\t}",
        text,
    );
    // The second check reuses both servers.
    try testing.expectEqual(@as(u32, 2), fixture.servers.count());
}

test "lsp check: a tie between servers adds no lsp line until server= keeps one" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const executable = try Io.Dir.cwd().realPathFileAlloc(testing.io, FAKE_LSP, arena);
    const fake = std.json.fmt(executable, .{});
    var stack = layers.empty_stack();
    stack.set(.session, .{ .members = &.{.{ .key = languages.KEY, .value = try arena.print(
        \\ [{{"id":"route-a","extensions":[".fk"],"lsp":{{"id":"first","markers":["first.json"],
        \\   "command":[{f},"serve"]}}}},
        \\  {{"id":"route-b","extensions":[".fk"],"lsp":{{"id":"second","markers":["second.json"],
        \\   "command":[{f},"serve"]}}}}]
    , .{ fake, fake }) }} });
    fixture.table = try languages.of_stack(arena, &stack);
    try fixture.write("ws/sub/a.fk", SOURCE);
    try fixture.write("ws/sub/first.json", "{}");
    try fixture.write("ws/sub/second.json", "{}");
    const text = try check_text(&fixture,
        \\local ok, report = check{paths={"sub/a.fk"}}
        \\text(tostring(ok))
        \\text(report)
        \\lsp{action="hover", path="sub/a.fk", line=1, column=4, server="second"}
        \\ok, report = check{paths={"sub/a.fk"}, expect="any"}
        \\text(report)
    );
    try testing.expectEqualStrings("true\n" ++
        "no check for: sub/a.fk (Settings → Code checks, ~/.ymir/checks.json)\n" ++
        "no check for: sub/a.fk (Settings → Code checks, ~/.ymir/checks.json)\n" ++
        "lsp second: 0 errors, 1 warnings, 0 other (push, S s)\n" ++
        "sub/a.fk:2:3: warning: fake warning v1\n\nSource at the failures:\nsub/a.fk:1-3\n" ++
        "     1\tfn alpha() {\n     2\t  beta(alpha)\n     3\t}", text);
}

test "lsp scout: several installed servers give no server until lsp keeps one" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const executable = try Io.Dir.cwd().realPathFileAlloc(testing.io, FAKE_LSP, arena);
    const fake = std.json.fmt(executable, .{});
    fixture.table = try languages.merge(arena, &.{try arena.print(
        \\[{{"id":"zig","lsp":{{"id":"first","markers":["first.json"],"command":[{f},"serve"]}}}},
        \\ {{"id":"zig-b","extensions":[".zig"],"lsp":{{"id":"second","command":[{f},"serve"]}}}}]
    , .{ fake, fake })});
    // A nearer marker would pick the first server for lsp; scout does not compare markers.
    try fixture.write("ws/first.json", "{}");
    var lsp_tool: tool_module.LspTool = .{ .client = &fixture.client, .table = &fixture.table };
    var root = try Io.Dir.cwd().openDir(testing.io, fixture.workspace, .{ .iterate = true });
    defer root.close(testing.io);
    var disk: DiskTree = .{ .io = testing.io, .root = root };
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    var scout: scout_tool.Scout = .{
        .io = testing.io,
        .tree = disk.tree(),
        .finder = finder_state.finder(),
        .store = null,
        .session = "",
        .semantic = lsp_tool.semantic(),
    };
    const request =
        \\{"path":"z.zig","queries":[{"id":"r","op":"references","symbol":"alpha"}]}
    ;
    // As the reference: the status unavailable, the ambiguity and the bounds as the coverage.
    const refused = try scout.call(arena, request, true);
    try expect_contains(refused.details_json, "\"status\":\"unavailable\",\"coverage\":\"" ++
        client_module.SCOUT_AMBIGUOUS ++ BOUNDS ++ "\"");
    const kept = try fixture.ask(.{
        .kind = .hover,
        .path = "z.zig",
        .line = 1,
        .symbol = "alpha",
        .server = "second",
    });
    try testing.expect(!kept.failed);
    const confirmed = try scout.call(arena, request, true);
    try testing.expect(std.mem.find(u8, confirmed.details_json, client_module.SCOUT_AMBIGUOUS) == null);
}

// The reference (a0301b53d, scout_relations_in) asks the server only at the name on the given
// line: "Scout never follows that guess". A line without the name gives no relation.
test "lsp scout: a line without the name asks nothing" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    const request: client_module.Request = .{
        .kind = .definition,
        .path = "z.zig",
        .line = 3,
        .symbol = "alpha",
        .route = .scout,
    };
    const scout = try fixture.ask(request);
    try testing.expect(!scout.failed);
    try testing.expectEqual(client_module.Source.server, scout.source);
    try testing.expectEqual(@as(usize, 0), scout.items.len);
    var navigate = request;
    navigate.route = .navigate;
    const guessed = try fixture.ask(navigate);
    try testing.expect(guessed.items.len > 0);
}

// reference: src/agent_core/scout_test.odin:8
test "reference scout: the relation seam stops before language server IO" {
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var lsp_tool: tool_module.LspTool = .{ .client = &fixture.client, .table = &fixture.table };
    const relations = lsp_tool.semantic();
    const arena = fixture.arena_state.allocator();
    const question: @import("../scout/query.zig").SemanticQuestion = .{
        .relation = .references,
        .root = fixture.workspace,
        .path = try std.fs.path.join(arena, &.{ fixture.workspace, "not-read" }),
        .line = 1,
        .name = "alpha",
        .offset = 0,
        .limit = 4,
    };
    var cancelled = question;
    cancelled.cancelled = true;
    const stopped = try relations.relations(relations.context, arena, cancelled);
    try testing.expectEqual(.cancelled, stopped.status);
    var expired = question;
    expired.deadline_ns = 0;
    const late = try relations.relations(relations.context, arena, expired);
    try testing.expectEqual(.timeout, late.status);
    const denied = try relations.relations(relations.context, arena, question);
    try testing.expectEqual(.blocked, denied.status);
}

/// The bounds after each semantic detail of a scout references query.
const BOUNDS = "; rejected targets 0; omitted returned targets 0; bounds: 2 seeds, 4 requests, " ++
    "8 targets/request, 4 edges; unqueried relations unknown";

// The reference (a0301b53d, scout_query_semantic) gives the server's status as the query's status
// and its detail with the relation bounds as the coverage; it has no LSP row and no text rows.
test "lsp scout E01: the semantic deadline gives the timeout status" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init(.{});
    defer fixture.deinit();
    var lsp_tool: tool_module.LspTool = .{ .client = &fixture.client, .table = &fixture.table };
    var root = try Io.Dir.cwd().openDir(testing.io, fixture.workspace, .{ .iterate = true });
    defer root.close(testing.io);
    var disk: DiskTree = .{ .io = testing.io, .root = root };
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    var scout: scout_tool.Scout = .{
        .io = testing.io,
        .tree = disk.tree(),
        .finder = finder_state.finder(),
        .store = null,
        .session = "",
        .semantic = lsp_tool.semantic(),
    };
    const arena = fixture.arena_state.allocator();
    // Confirmed rows: no LSP account line, and no text Odin does not have.
    const semantic = try scout.call(arena,
        \\{"path":"z.zig","queries":[{"id":"r","op":"references","symbol":"alpha"}]}
    , false);
    try testing.expect(std.mem.find(u8, semantic.text, "[LSP ") == null);
    try testing.expect(
        std.mem.find(u8, semantic.text, "References from the language server.") == null,
    );
    try testing.expect(
        std.mem.find(
            u8,
            semantic.text,
            "semantic; references the language server resolved",
        ) == null,
    );
    try testing.expect(std.mem.find(u8, semantic.text, "Uses of") == null);
    const bounds = "; rejected targets 0; omitted returned targets 0; bounds: 2 seeds, " ++
        "4 requests, 8 targets/request, 4 edges; unqueried relations unknown";
    // No server: the status unavailable, and the no-server line as the coverage.
    const syntax = try scout.call(arena,
        \\{"path":"m.lua","queries":[{"id":"r","op":"references","symbol":"alpha"}]}
    , true);
    try expect_contains(syntax.text, "r (references): unavailable; partial\n");
    try testing.expect(std.mem.find(u8, syntax.text, "[LSP ") == null);
    try testing.expect(std.mem.find(u8, syntax.text, "Uses of") == null);
    try expect_contains(syntax.details_json, "\"status\":\"unavailable\",\"coverage\":\"lsp: " ++
        "no language server for m.lua: lua-missing (ymir-no-such-language-server not found " ++
        "on PATH). Install one, or add another in ");
    try expect_contains(syntax.details_json, bounds ++ "\"");
    // A server that does not answer: 1 s, then `timeout`.
    const clock = fixture.system.clock();
    const started = clock.monotonic_ns();
    const late = try scout.call(arena,
        \\{"path":"h.py","queries":[{"id":"r","op":"references","symbol":"alpha"}]}
    , true);
    try expect_contains(late.text, "r (references): timeout; partial\n");
    try expect_contains(
        late.details_json,
        "\"status\":\"timeout\",\"coverage\":\"navigation deadline reached" ++ bounds ++ "\"",
    );
    try testing.expect(clock.monotonic_ns() - started < 3 * std.time.ns_per_s);
    // At most 2 questions per scout call: the third query's semantic budget is spent.
    const spent = try scout.call(arena,
        \\{"path":".","queries":[{"id":"a","op":"references","path":"z.zig","symbol":"alpha"},{"id":"b","op":"references","path":"m.lua","symbol":"alpha"},{"id":"c","op":"references","path":"h.py","symbol":"alpha"}]}
    , true);
    try expect_contains(spent.text, "c (references): budget_exhausted; partial\n");
    try expect_contains(
        spent.details_json,
        "\"status\":\"budget_exhausted\",\"coverage\":\"semantic fanout or deadline " ++
            "exhausted; narrow queries\"",
    );
    try testing.expect(std.mem.find(u8, spent.text, "[LSP ") == null);
}
