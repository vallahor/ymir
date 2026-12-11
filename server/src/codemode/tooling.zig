//! The code tooling list: which tools cover the project's file types, in the system prompt and
//! as one `[ymir tooling]` notice when it changes mid-session.
//!
//! The project's file types are the extensions of its listed files (`git ls-files -z`); a code
//! type under SHARE_MIN_PERCENT of the code files is left out. A `Probe` passed in says which
//! tool covers a file type. The block goes into the system text after the pin, as the policy
//! block does: a change keeps the sent text, so the cached prefix stays, and the model gets one
//! notice instead (agent.zig, `tooling_notice`); the notice is stored as a session item.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const language_of = @import("../scout/line_finder.zig").language_of;
const grammars = @import("../syntax/grammars.zig");
const languages = @import("../settings/languages.zig");
const lsp_config = @import("../lsp/config.zig");
const Store = @import("../syntax/installer.zig");
const description = @import("description.zig");

/// Bytes read from `git ls-files -z` and counted by `file_types` at most.
pub const LISTING_BYTES_MAX: usize = 8 * 1024 * 1024;
const GIT_WAIT_MS_MAX = 5_000;

comptime {
    assert(LISTING_BYTES_MAX < std.math.maxInt(u32));
}
/// A code file type under this share of the code files is left out.
pub const SHARE_MIN_PERCENT: u32 = 5;
/// File types listed at most.
pub const TYPES_MAX: u32 = 32;
/// The longest extension kept, the dot included.
const EXTENSION_MAX: u32 = 16;
/// The tools are checked again at a request at most this often (the files are listed once).
pub const RECHECK_NS: u64 = 30 * std.time.ns_per_s;

pub const OPEN = "\n<code_tooling>\n";
pub const CLOSE = "</code_tooling>\n";
pub const NOTICE = "[ymir tooling] The code tooling changed; this list replaces the one in the " ++
    "system prompt.";
pub const NOTICE_NONE = "[ymir tooling] The code tooling changed: no tree-sitter grammar or LSP " ++
    "server covers this project's file types now; the code_tooling list in the system prompt no " ++
    "longer holds.";

/// A tool the list names.
pub const Tool = enum {
    tree_sitter,
    lsp,

    /// The line of the block, with the extensions the tool covers.
    fn line(tool: Tool) []const u8 {
        return switch (tool) {
            .tree_sitter => "Tree-sitter covers {s}: outline, symbols, callers, refs and region " ++
                "work on these files.\n",
            .lsp => "LSP covers {s}: use lsp definitions/references/symbols to navigate these " ++
                "files.\n",
        };
    }
};

/// Which tool covers a file type now: the server's grammars and language servers, or a fake.
pub const Probe = struct {
    context: *anyopaque,
    covers: *const fn (context: *anyopaque, file_type: FileType, tool: Tool) bool,

    /// No tool covers any language: the block is empty.
    pub const none: Probe = .{
        .context = @ptrCast(@constCast(&NONE_STATE)),
        .covers = covers_none,
    };
};

const NONE_STATE: u8 = 0;

/// The tooling block now, for the recheck at a request: the session's file types against the
/// probe. The text lives in `arena`.
pub const Source = struct {
    context: *anyopaque,
    block: *const fn (context: *anyopaque, arena: Allocator) Allocator.Error![]const u8,
};

fn covers_none(_: *anyopaque, _: FileType, _: Tool) bool {
    return false;
}

/// The probe of the running server: tree-sitter covers a language when a grammar with an outline
/// query is present (built in, or installed in the store) for its files; a grammar that can be
/// downloaded but is not installed does not count. LSP covers a type when the language table
/// gives its first listed file a server that does not skip the file's folder and whose program
/// is installed (on PATH or at its path). The probe starts no server.
pub const SystemProbe = struct {
    io: Io,
    /// The table of the session's settings; it outlives the probe.
    table: *const languages.Table,
    /// The PATH the servers start with.
    path_env: []const u8,
    checks_files: lsp_config.ChecksFiles = lsp_config.NO_CHECKS,
    /// Each answer's scratch memory, reset per call.
    scratch: std.heap.ArenaAllocator,
    /// The grammar store: its user grammars cover their types too. Null: the built-in and
    /// pinned grammars only.
    store: ?*Store = null,

    pub fn init(
        gpa: Allocator,
        io: Io,
        table: *const languages.Table,
        path_env: []const u8,
    ) SystemProbe {
        return .{ .io = io, .table = table, .path_env = path_env, .scratch = .init(gpa) };
    }

    pub fn deinit(system: *SystemProbe) void {
        system.scratch.deinit();
        system.* = undefined;
    }

    pub fn probe(system: *SystemProbe) Probe {
        return .{ .context = system, .covers = covers };
    }

    fn covers(context: *anyopaque, file_type: FileType, tool: Tool) bool {
        const system: *SystemProbe = @ptrCast(@alignCast(context));
        return switch (tool) {
            .tree_sitter => {
                const extension = file_type.extension[1..];
                if (grammars.known_of_extension(extension)) |known| switch (known) {
                    .builtin => return grammars.outline_of(known).len > 0,
                    .download => {},
                };
                const store = system.store orelse return false;
                return store.has_installed(extension);
            },
            .lsp => {
                defer _ = system.scratch.reset(.retain_capacity);
                // No memory for the probe: the tool counts as missing.
                return system.server_installed(file_type.path) catch |err| switch (err) {
                    error.OutOfMemory => false,
                };
            },
        };
    }

    /// Any server that reads `path` and does not skip its folder is installed: a tie between
    /// servers still covers the type, since lsp{server=...} picks one.
    fn server_installed(system: *SystemProbe, path: []const u8) Allocator.Error!bool {
        const arena = system.scratch.allocator();
        for (try lsp_config.candidates_with_checks(
            arena,
            system.io,
            system.checks_files,
            system.table,
            path,
        )) |candidate| {
            if (lsp_config.skipped_folder(path, candidate.config.skip) != null) continue;
            const program = candidate.config.command[0];
            if (try lsp_config.find_program(arena, system.io, system.path_env, program) != null)
                return true;
        }
        return false;
    }
};

pub const FileType = struct {
    /// ".zig": lower case, the dot included.
    extension: []const u8,
    /// The first listed file of the type, relative to the workspace: the language server is
    /// found by it.
    path: []const u8,
};

const NON_CODE = std.StaticStringMap(void).initComptime(.{
    .{"markdown"}, .{"html"},   .{"xml"},  .{"svg"},    .{"yaml"}, .{"toml"},  .{"ini"},
    .{"conf"},     .{"config"}, .{"git"},  .{"docker"}, .{"make"}, .{"cmake"}, .{"text"},
    .{"json"},     .{"csv"},    .{"lock"},
});

fn code_extensions(
    arena: Allocator,
    table: *const languages.Table,
) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var extensions: std.StringHashMapUnmanaged(void) = .empty;
    for (table.entries) |entry| {
        if (NON_CODE.has(entry.id) or entry.get("comment") == null) continue;
        const raw = entry.get("extensions") orelse continue;
        const names = std.json.parseFromSliceLeaky([]const []const u8, arena, raw, .{}) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
        for (names) |name| {
            if (name.len > EXTENSION_MAX) continue;
            const lower = std.ascii.lowerString(try arena.alloc(u8, name.len), name);
            try extensions.put(arena, lower, {});
        }
    }
    return extensions;
}

/// List tracked files. A failed listing is different from an empty checkout.
pub fn list_files(
    arena: Allocator,
    io: Io,
    root: []const u8,
    env: []const []const u8,
) Allocator.Error!?[]const u8 {
    var environment: std.process.Environ.Map = .init(arena);
    defer environment.deinit();
    for (env) |assignment| {
        const name, const value = std.mem.cutScalar(u8, assignment, '=') orelse continue;
        // Windows can include per-drive entries such as =C:=C:\\work. Git uses an explicit root.
        if (std.process.Environ.Map.validateKeyForPut(name)) try environment.put(name, value);
    }
    const result = std.process.run(arena, io, .{
        .argv = &.{ "git", "-C", root, "ls-files", "-z" },
        .environ_map = if (env.len == 0) null else &environment,
        .stdout_limit = .limited(LISTING_BYTES_MAX),
        .stderr_limit = .limited(LISTING_BYTES_MAX),
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(GIT_WAIT_MS_MAX), .clock = .awake } },
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (result.term.success()) result.stdout else null;
}

pub const FileTypesError = Allocator.Error || error{ListingTooLarge};

/// The code file types of `listing` (paths split by NUL), in extension order.
pub fn file_types(
    arena: Allocator,
    listing: []const u8,
    table: *const languages.Table,
) FileTypesError![]const FileType {
    if (listing.len > LISTING_BYTES_MAX) return error.ListingTooLarge;
    const Count = struct {
        extension: []const u8,
        files: u32,
        path: []const u8,
    };
    const eligible = try code_extensions(arena, table);
    var counts: std.ArrayList(Count) = .empty;
    var total: u32 = 0;
    var files: u32 = 0;
    var it = std.mem.splitScalar(u8, listing, 0);
    while (it.next()) |path| {
        files += 1;
        const base = path[if (std.mem.findScalarLast(u8, path, '/')) |slash| slash + 1 else 0..];
        if (base.len == 0 or base[0] == '.') continue;
        const dot = std.mem.findScalarLast(u8, base, '.') orelse continue;
        const extension = base[dot..];
        assert(extension[0] == '.');
        if (extension.len > EXTENSION_MAX) continue;
        var buffer: [EXTENSION_MAX]u8 = undefined;
        const lower = std.ascii.lowerString(&buffer, extension);
        if (!eligible.contains(lower)) continue;
        total += 1;
        for (counts.items) |*count| {
            if (std.mem.eql(u8, count.extension, lower)) {
                count.files += 1;
                break;
            }
        } else {
            if (counts.items.len == TYPES_MAX) continue;
            try counts.append(arena, .{
                .extension = try arena.dupe(u8, lower),
                .files = 1,
                .path = try arena.dupe(u8, path),
            });
        }
    }
    assert(counts.items.len <= TYPES_MAX);
    assert(files <= listing.len + 1);
    assert(total <= files);
    var out: std.ArrayList(FileType) = .empty;
    for (counts.items) |count| {
        if (@as(u64, count.files) * 100 < @as(u64, total) * SHARE_MIN_PERCENT) continue;
        try out.append(arena, .{
            .extension = count.extension,
            .path = count.path,
        });
    }
    std.mem.sortUnstable(FileType, out.items, {}, struct {
        fn less(_: void, a: FileType, b: FileType) bool {
            return std.mem.order(u8, a.extension, b.extension) == .lt;
        }
    }.less);
    return out.items;
}

/// The block of the system text: "" when no tool covers a project file type.
pub fn section(arena: Allocator, types: []const FileType, probe: Probe) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    inline for (comptime std.enums.values(Tool)) |tool| {
        var covered: std.ArrayList(u8) = .empty;
        for (types) |file_type| {
            if (!probe.covers(probe.context, file_type, tool)) continue;
            if (covered.items.len > 0) try covered.append(arena, ' ');
            try covered.appendSlice(arena, file_type.extension);
        }
        if (covered.items.len > 0) try out.print(arena, comptime tool.line(), .{covered.items});
    }
    if (out.items.len == 0) return "";
    assert(out.items[out.items.len - 1] == '\n');
    return std.mem.concat(arena, u8, &.{ OPEN, out.items, CLOSE });
}

/// The block `text` names a type that `tool` covers.
fn covers_in(text: []const u8, tool: Tool) bool {
    const head = switch (tool) {
        .tree_sitter => "\nTree-sitter covers ",
        .lsp => "\nLSP covers ",
    };
    return std.mem.find(u8, text, head) != null;
}

/// Some type of `types` is covered by `tool` now.
pub fn covers_any(types: []const FileType, probe: Probe, tool: Tool) bool {
    for (types) |file_type| {
        if (probe.covers(probe.context, file_type, tool)) return true;
    }
    return false;
}

/// The tooling block of one agent: the block in force, the one sent after the pin and the one
/// the model knows. The caller holds its lock around each call; the texts are owned by `gpa`.
pub const Block = struct {
    now: std.ArrayList(u8) = .empty,
    sent: std.ArrayList(u8) = .empty,
    known: std.ArrayList(u8) = .empty,

    pub fn deinit(block: *Block, gpa: Allocator) void {
        block.now.deinit(gpa);
        block.sent.deinit(gpa);
        block.known.deinit(gpa);
    }

    /// The block in force from now on.
    pub fn set(block: *Block, gpa: Allocator, text: []const u8) Allocator.Error!void {
        block.now.clearRetainingCapacity();
        try block.now.appendSlice(gpa, text);
    }

    /// A fresh prefix goes out: it carries the block in force, and the model knows it.
    pub fn adopt(block: *Block, gpa: Allocator) Allocator.Error!void {
        block.sent.clearRetainingCapacity();
        try block.sent.appendSlice(gpa, block.now.items);
        block.known.clearRetainingCapacity();
        try block.known.appendSlice(gpa, block.now.items);
        assert(std.mem.eql(u8, block.sent.items, block.known.items));
    }

    /// The notice for a block the model does not know yet, in `arena`; null: none. `sent` is the
    /// codemode description the request sends: the pin keeps it on a tooling change, so a tool
    /// that covers a type now and whose codemode line `sent` lacks comes with that line.
    pub fn notice(
        block: *Block,
        arena: Allocator,
        gpa: Allocator,
        sent: []const u8,
    ) Allocator.Error!?[]const u8 {
        if (std.mem.eql(u8, block.known.items, block.now.items)) return null;
        block.known.clearRetainingCapacity();
        try block.known.appendSlice(gpa, block.now.items);
        const now = block.now.items;
        assert(std.mem.eql(u8, block.known.items, now));
        if (now.len == 0) return NOTICE_NONE;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, NOTICE);
        try out.appendSlice(arena, now);
        if (covers_in(now, .tree_sitter) and std.mem.find(u8, sent, description.TS_LINE) == null) {
            try out.appendSlice(arena, std.mem.trimStart(u8, description.TS_LINE, " "));
        }
        if (covers_in(now, .lsp) and std.mem.find(u8, sent, description.LSP_LINE) == null) {
            try out.appendSlice(arena, std.mem.trimStart(u8, description.LSP_LINE, " "));
        }
        return out.items;
    }
};

const testing = std.testing;

const FakeProbe = struct {
    fn covers(_: *anyopaque, file_type: FileType, tool: Tool) bool {
        const language = language_of(file_type.path);
        return switch (tool) {
            .tree_sitter => language == .zig or language == .lua,
            .lsp => language == .zig,
        };
    }
};

// reference: src/agent_core/tooling_test.odin:91
test "tooling: file types by share, the block per tool, and the notice on a change" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // 20 code files: one .sh is 5% (kept); README.md and .gitignore are not code.
    var listing: std.ArrayList(u8) = .empty;
    for (0..15) |i| try listing.print(arena, "src/f{d}.zig\x00", .{i});
    for (0..4) |i| try listing.print(arena, "tools/t{d}.LUA\x00", .{i});
    try listing.appendSlice(arena, "run.sh\x00README.md\x00.gitignore");
    const table = try languages.merge(arena, &.{});
    const types = try file_types(arena, listing.items, &table);
    try testing.expectEqual(@as(usize, 3), types.len);
    try testing.expectEqualStrings(".lua", types[0].extension);
    try testing.expectEqualStrings(".sh", types[1].extension);
    try testing.expectEqualStrings(".zig", types[2].extension);
    try testing.expectEqualStrings("tools/t0.LUA", types[0].path);
    try testing.expectEqualStrings("run.sh", types[1].path);
    try testing.expectEqualStrings("src/f0.zig", types[2].path);
    const probe: Probe = .{
        .context = @ptrCast(@constCast(&NONE_STATE)),
        .covers = FakeProbe.covers,
    };
    const text = try section(arena, types, probe);
    try testing.expectEqualStrings(OPEN ++
        "Tree-sitter covers .lua .zig: outline, symbols, callers, refs and region work on these " ++
        "files.\n" ++
        "LSP covers .zig: use lsp definitions/references/symbols to navigate these files.\n" ++
        CLOSE, text);
    try testing.expectEqualStrings("", try section(arena, types, .none));
    try testing.expect(covers_any(types, probe, .lsp) and covers_any(types, probe, .tree_sitter));
    try testing.expect(!covers_any(types[0..2], probe, .lsp));
    try testing.expect(!covers_any(types, .none, .tree_sitter));

    var block: Block = .{};
    defer block.deinit(testing.allocator);
    try block.set(testing.allocator, text);
    try block.adopt(testing.allocator);
    const full = description.TS_LINE ++ description.LSP_LINE;
    try testing.expectEqual(
        @as(?[]const u8, null),
        try block.notice(arena, testing.allocator, full),
    );
    try block.set(testing.allocator, "");
    try testing.expectEqualStrings(
        NOTICE_NONE,
        (try block.notice(arena, testing.allocator, full)).?,
    );
    try testing.expectEqual(
        @as(?[]const u8, null),
        try block.notice(arena, testing.allocator, full),
    );
    try block.set(testing.allocator, text);
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ NOTICE, text }),
        (try block.notice(arena, testing.allocator, full)).?,
    );
    // The sent description lacks the codemode lines of the tools that cover a type now.
    try block.set(testing.allocator, "");
    _ = try block.notice(arena, testing.allocator, "");
    try block.set(testing.allocator, text);
    const lines = description.TS_LINE["  ".len..] ++ description.LSP_LINE["  ".len..];
    try testing.expectEqualStrings(
        try std.mem.concat(arena, u8, &.{ NOTICE, text, lines }),
        (try block.notice(arena, testing.allocator, "")).?,
    );
    try block.set(testing.allocator, "");
    _ = try block.notice(arena, testing.allocator, "");
    try block.set(testing.allocator, text);
    try testing.expectEqualStrings(
        try std.mem.concat(
            arena,
            u8,
            &.{ NOTICE, text, std.mem.trimStart(u8, description.LSP_LINE, " ") },
        ),
        (try block.notice(arena, testing.allocator, description.TS_LINE)).?,
    );
    // The sent block stays until a fresh prefix adopts.
    try testing.expectEqualStrings(text, block.sent.items);
}

// reference: src/agent_core/tooling_test.odin:28
test "tooling: the system probe fills the block when a grammar or a server covers a type" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // The test binary stands in for an installed language server of zig.
    const program = try std.process.executablePathAlloc(testing.io, arena);
    const layer = try arena.print(
        "[{{\"id\":\"zig\",\"lsp\":{{\"id\":\"zls\",\"command\":[{f}]}}}}]",
        .{std.json.fmt(program, .{})},
    );
    const table = try languages.merge(arena, &.{layer});
    var system: SystemProbe = .init(testing.allocator, testing.io, &table, "");
    defer system.deinit();
    const types = [_]FileType{
        .{ .extension = ".js", .path = "a.js" },
        .{ .extension = ".ts", .path = "a.ts" },
        .{ .extension = ".zig", .path = "src/a.zig" },
    };
    try testing.expectEqualStrings(OPEN ++
        "Tree-sitter covers .js .ts .zig: outline, symbols, callers, refs and region work on " ++
        "these " ++
        "files.\n" ++
        "LSP covers .zig: use lsp definitions/references/symbols to navigate these files.\n" ++
        CLOSE, try section(arena, &types, system.probe()));
}

// reference: src/checks/lsp_route_test.odin:14
test "tooling: a missing server gives no LSP line; another installed server of the type does" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const types = [_]FileType{.{ .extension = ".zig", .path = "a.zig" }};
    const tree_sitter = "Tree-sitter covers .zig: outline, symbols, callers, refs and " ++
        "region work on these files.\n";
    const missing = try languages.merge(arena, &.{
        \\[{"id":"zig","lsp":{"id":"zls","command":["ymir-no-such-language-server"]}}]
    });
    var without: SystemProbe = .init(testing.allocator, testing.io, &missing, "/usr/bin:/bin");
    defer without.deinit();
    try testing.expectEqualStrings(
        OPEN ++ tree_sitter ++ CLOSE,
        try section(arena, &types, without.probe()),
    );
    // The first server of .zig is missing; a second one is installed.
    const program = try std.process.executablePathAlloc(testing.io, arena);
    const second = try languages.merge(arena, &.{try arena.print(
        \\[{{"id":"zig","lsp":{{"id":"zls","command":["ymir-no-such-language-server"]}}}},
        \\ {{"id":"zig-other","extensions":[".zig"],"lsp":{{"id":"other","command":[{f}]}}}}]
    , .{std.json.fmt(program, .{})})});
    var with: SystemProbe = .init(testing.allocator, testing.io, &second, "/usr/bin:/bin");
    defer with.deinit();
    try testing.expectEqualStrings(OPEN ++ tree_sitter ++
        "LSP covers .zig: use lsp definitions/references/symbols to navigate these files.\n" ++
        CLOSE, try section(arena, &types, with.probe()));
}

// reference: src/checks/lsp_route_test.odin:14
test "tooling: a server that skips the folder of the first file of a type gives no LSP line" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const program = try std.process.executablePathAlloc(testing.io, arena);
    const table = try languages.merge(arena, &.{try arena.print(
        \\[{{"id":"zig","lsp":{{"id":"zls","skip":["vendor"],"command":[{f}]}}}}]
    , .{std.json.fmt(program, .{})})});
    var system: SystemProbe = .init(testing.allocator, testing.io, &table, "");
    defer system.deinit();
    const tree_sitter = OPEN ++ "Tree-sitter covers .zig: outline, symbols, callers, refs and " ++
        "region work on these files.\n";
    const skipped = [_]FileType{
        .{ .extension = ".zig", .path = "lib/vendor/a.zig" },
    };
    try testing.expectEqualStrings(
        tree_sitter ++ CLOSE,
        try section(arena, &skipped, system.probe()),
    );
    const read = [_]FileType{.{ .extension = ".zig", .path = "lib/a.zig" }};
    try testing.expectEqualStrings(tree_sitter ++
        "LSP covers .zig: use lsp definitions/references/symbols to navigate these files.\n" ++
        CLOSE, try section(arena, &read, system.probe()));
}

// reference: src/agent_core/tooling_test.odin:28
test "tooling: the system probe gives no block when no grammar and no server covers a type" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    // No built-in shell outline or configured shell server.
    const table = try languages.merge(arena, &.{});
    var system: SystemProbe = .init(testing.allocator, testing.io, &table, "");
    defer system.deinit();
    const types = [_]FileType{.{ .extension = ".sh", .path = "a.sh" }};
    try testing.expectEqualStrings("", try section(arena, &types, system.probe()));
}

test "tooling: non-code files sorting first do not push later code files out of file_types" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var listing: std.ArrayList(u8) = .empty;
    // More than the former 20,000-file cap of non-code files before the code directory.
    try listing.ensureTotalCapacity(arena, 25_000 * 20);
    for (0..25_000) |i| try listing.print(arena, "docs/f{d}.log\x00", .{i});
    for (0..25) |i| try listing.print(arena, "src/f{d}.zig\x00", .{i});
    const table = try languages.merge(arena, &.{});
    const types = try file_types(arena, listing.items, &table);
    try testing.expectEqual(@as(usize, 1), types.len);
    try testing.expectEqualStrings(".zig", types[0].extension);
    try testing.expectEqualStrings("src/f0.zig", types[0].path);
}

test "tooling: file_types rejects a listing larger than LISTING_BYTES_MAX" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const oversized = try arena.alloc(u8, LISTING_BYTES_MAX + 1);
    @memset(oversized, 'a');
    const table = try languages.merge(arena, &.{});
    try testing.expectError(error.ListingTooLarge, file_types(arena, oversized, &table));
}
