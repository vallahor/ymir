//! Prompt texts of the user and the project over the embedded ones (texts.zig).
//!
//! `<root>/.ymir/prompts/<file>.zon` wins over `~/.ymir/prompts/<file>.zon`, key by key; a file
//! names only the keys it changes. A fault in a file in force is a refusal that names the file
//! and the key: no fault falls back to another text. The project files hold no force before the
//! user approves their content (`ymir-server prompts trust`): a repository can bring them. The
//! approval is a row of the plugin consent store with the hash of the files.
const std = @import("std");
const Allocator = std.mem.Allocator;
const texts = @import("texts.zig");
const confined_file = @import("confined_file.zig");
const description = @import("../codemode/description.zig");
const help = @import("../codemode/help.zig");
const consent = @import("../plugin/consent.zig");
const paths = @import("../platform/paths.zig");
const store = @import("../store/store.zig");
const sqlite = @import("sqlite");

pub const REL_DIR = ".ymir/prompts";
pub const FILE_BYTES_MAX: u32 = 256 * 1024;
pub const TEXT_BYTES_MAX: u32 = 32 * 1024;
/// Claude Code cuts an MCP tool description after this many bytes.
const POINTER_BYTES_MAX: u32 = 2048;
/// The id of the approval row: no plugin id starts with `@`.
const CONSENT_ID = "@prompts";
const DETAIL_BYTES_MAX = 400;

pub const Tier = enum { user, project };

pub const Sources = struct {
    root: []const u8,
    home: []const u8,
    /// The plugin consent store.
    store_path: []const u8,

    fn folder(sources: Sources, tier: Tier) []const u8 {
        return switch (tier) {
            .user => sources.home,
            .project => sources.root,
        };
    }
};

pub const Loaded = struct {
    overrides: []const texts.Override,
    /// Project files wait for approval: one line for the person, else empty.
    notice: []const u8 = "",
};

/// A value, or the sentence that says what is wrong with a file.
pub fn Outcome(comptime T: type) type {
    return union(enum) { ok: T, refused: []const u8 };
}

/// The files of one tier as read from disk: the approval and the parser see the same bytes.
const Files = struct {
    bytes: std.enums.EnumArray(texts.File, ?[]const u8) = .initFill(null),
    /// The first file that cannot be read.
    refused: ?[]const u8 = null,

    fn empty(files: *const Files) bool {
        if (files.refused != null) return false;
        for (files.bytes.values) |bytes| if (bytes != null) return false;
        return true;
    }

    fn fingerprint(files: *const Files) [64]u8 {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        for (std.enums.values(texts.File)) |file| {
            const bytes = files.bytes.get(file) orelse continue;
            var size: [8]u8 = undefined;
            std.mem.writeInt(u64, &size, bytes.len, .little);
            hash.update(@tagName(file));
            hash.update(&.{0});
            hash.update(&size);
            hash.update(bytes);
        }
        return std.fmt.bytesToHex(hash.finalResult(), .lower);
    }
};

pub fn path_of(
    arena: Allocator,
    sources: Sources,
    tier: Tier,
    file: texts.File,
) Allocator.Error![]const u8 {
    return arena.print("{s}/" ++ REL_DIR ++ "/{t}.zon", .{ sources.folder(tier), file });
}

fn read_files(
    arena: Allocator,
    io: std.Io,
    sources: Sources,
    tier: Tier,
) Allocator.Error!Files {
    var files: Files = .{};
    // A project in the home folder has one set of files, the user's.
    if (tier == .project and std.mem.eql(u8, sources.root, sources.home)) return files;
    for (std.enums.values(texts.File)) |file| {
        switch (try confined_file.read(arena, io, .{
            .root = sources.folder(tier),
            .rel_dir = REL_DIR,
            .file_name = try arena.print("{t}.zon", .{file}),
            .label = try path_of(arena, sources, tier, file),
            .bytes_max = FILE_BYTES_MAX,
        })) {
            .ok => |bytes| files.bytes.set(file, bytes),
            .not_found => {},
            .refused => |why| files.refused = files.refused orelse why,
        }
    }
    return files;
}

/// The approval names the resolved root: a link to the project is the same project.
fn resolved(arena: Allocator, io: std.Io, sources: Sources) Allocator.Error!Sources {
    return .{
        .root = try resolved_folder(arena, io, sources.root),
        .home = try resolved_folder(arena, io, sources.home),
        .store_path = sources.store_path,
    };
}

fn resolved_folder(arena: Allocator, io: std.Io, folder: []const u8) Allocator.Error![]const u8 {
    return paths.real_path(arena, io, folder) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => folder,
    };
}

/// The overrides in force for a new session of the project.
pub fn load(arena: Allocator, io: std.Io, given: Sources) Allocator.Error!Outcome(Loaded) {
    const sources = try resolved(arena, io, given);
    var out: std.ArrayList(texts.Override) = .empty;
    const user = try read_files(arena, io, sources, .user);
    switch (try check_files(arena, sources, .user, &user, &out)) {
        .ok => {},
        .refused => |why| return .{ .refused = why },
    }
    const project = try read_files(arena, io, sources, .project);
    if (project.empty()) return .{ .ok = .{ .overrides = out.items } };
    if (project.refused != null or !try approved(arena, sources, &project)) {
        const why = project.refused orelse "they need your approval";
        return .{ .ok = .{ .overrides = out.items, .notice = try arena.print(
            "The project's prompt files in " ++ REL_DIR ++ " are not used: {s}. Read them, " ++
                "then run: ymir-server prompts trust --root \"{s}\" --state \"{s}\". " ++
                "New sessions use them after that.",
            .{ why, sources.root, std.fs.path.dirname(sources.store_path) orelse "." },
        ) } };
    }
    // After the user's texts: `install` keeps the last text of a key.
    switch (try check_files(arena, sources, .project, &project, &out)) {
        .ok => {},
        .refused => |why| return .{ .refused = why },
    }
    return .{ .ok = .{ .overrides = out.items } };
}

/// The files of a tier, whole, for `prompts check`: also the project files with no approval.
pub fn check(
    arena: Allocator,
    io: std.Io,
    given: Sources,
    tier: Tier,
) Allocator.Error!Outcome([]const texts.Override) {
    const sources = try resolved(arena, io, given);
    var out: std.ArrayList(texts.Override) = .empty;
    const files = try read_files(arena, io, sources, tier);
    return check_files(arena, sources, tier, &files, &out);
}

fn check_files(
    arena: Allocator,
    sources: Sources,
    tier: Tier,
    files: *const Files,
    out: *std.ArrayList(texts.Override),
) Allocator.Error!Outcome([]const texts.Override) {
    const start = out.items.len;
    if (try parse_files(arena, sources, tier, files, out)) |why| return .{ .refused = why };
    for (out.items[start..]) |override| {
        const name = unknown_call(override.text) orelse continue;
        const file = override.id.file();
        return .{ .refused = try arena.print("{s}:{d}: key {s}: {s}{{}} is no codemode function", .{
            try path_of(arena, sources, tier, file),
            key_line(files.bytes.get(file).?, override.id.name()),
            override.id.name(),
            name,
        }) };
    }
    return .{ .ok = out.items };
}

pub const TrustError = Allocator.Error || consent.OpenError || error{Sqlite};

/// Approves the project files as they are now, after a full check. The count of their texts.
pub fn trust(
    arena: Allocator,
    io: std.Io,
    given: Sources,
) TrustError!Outcome(usize) {
    const sources = try resolved(arena, io, given);
    const files = try read_files(arena, io, sources, .project);
    if (files.empty()) return .{ .refused = "the project has no file in " ++ REL_DIR };
    var out: std.ArrayList(texts.Override) = .empty;
    const checked = switch (try check_files(arena, sources, .project, &files, &out)) {
        .ok => |overrides| overrides,
        .refused => |why| return .{ .refused = why },
    };
    var refusal: store.Refusal = .{};
    var db = try consent.open_store(try arena.dupeSentinel(u8, sources.store_path, 0), &refusal);
    defer db.close();
    const hash = files.fingerprint();
    try consent.write(
        arena,
        db,
        sources.root,
        CONSENT_ID,
        .{ .trusted = &hash, .enabled = true },
    );
    return .{ .ok = checked.len };
}

/// Fails closed: a store that does not open or read approves nothing.
fn approved(arena: Allocator, sources: Sources, files: *const Files) Allocator.Error!bool {
    var refusal: store.Refusal = .{};
    var db = consent.open_read_only(
        try arena.dupeSentinel(u8, sources.store_path, 0),
        &refusal,
    ) catch |err| {
        if (err != error.FileNotFound) std.log.warn("prompts: the approval store: {t}", .{err});
        return false;
    };
    defer db.close();
    const policy = consent.read(arena, db, sources.root, CONSENT_ID) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |failure| {
            std.log.warn("prompts: the approval store: {t}", .{failure});
            return false;
        },
    };
    return policy.enabled and std.mem.eql(u8, policy.trusted, &files.fingerprint());
}

/// Appends the texts of the files; a sentence when one is refused.
fn parse_files(
    arena: Allocator,
    sources: Sources,
    tier: Tier,
    files: *const Files,
    out: *std.ArrayList(texts.Override),
) Allocator.Error!?[]const u8 {
    if (files.refused) |why| return why;
    inline for (comptime std.enums.values(texts.File)) |file| {
        if (files.bytes.get(file)) |bytes| {
            const label = try path_of(arena, sources, tier, file);
            if (try parse(arena, file, bytes, label, out)) |why| return why;
        }
    }
    return null;
}

/// The value of a key that the file does not name, known by its address.
const UNSET: []const u8 = "\x00unset";

/// A struct with one text field per key of `file`.
fn Schema(comptime file: texts.File) type {
    @setEvalBranchQuota(100_000);
    const names = @typeInfo(texts.Key(file)).@"enum".field_names;
    return @Struct(.auto, null, names, &@splat([]const u8), &@splat(.{
        .default_value_ptr = @ptrCast(&UNSET),
    }));
}

fn parse(
    arena: Allocator,
    comptime file: texts.File,
    bytes: []const u8,
    label: []const u8,
    out: *std.ArrayList(texts.Override),
) Allocator.Error!?[]const u8 {
    if (std.mem.findScalar(u8, bytes, 0) != null) {
        return try arena.print("{s}: a NUL byte", .{label});
    }
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    @setEvalBranchQuota(100_000);
    const parsed = std.zon.parse.fromSlice(Schema(file), .{
        .gpa = arena,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, bytes, 0),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return try syntax_fault(arena, bytes, label, &diagnostics),
    };
    inline for (comptime std.enums.values(texts.Key(file))) |key| {
        const text = @field(parsed, @tagName(key));
        if (text.ptr != UNSET.ptr) {
            const id = texts.id_of(file, key);
            if (try text_fault(arena, id, text)) |why| return try arena.print(
                "{s}:{d}: key {t}: {s}",
                .{ label, key_line(bytes, @tagName(key)), key, why },
            );
            try out.append(arena, .{ .id = id, .text = text });
        }
    }
    return null;
}

/// The first error of the parser and the key it is in.
fn syntax_fault(
    arena: Allocator,
    bytes: []const u8,
    label: []const u8,
    diagnostics: *const std.zon.parse.Diagnostics,
) Allocator.Error![]const u8 {
    const full = try arena.print("{f}", .{diagnostics.fmt(label)});
    const line = full[0 .. std.mem.findScalar(u8, full, '\n') orelse full.len];
    const detail = line[0..@min(line.len, DETAIL_BYTES_MAX)];
    const key = if (std.mem.startsWith(u8, detail, label) and detail.len > label.len) blk: {
        const place = detail[label.len + 1 ..];
        const end = std.mem.findScalar(u8, place, ':') orelse break :blk "";
        const number = std.fmt.parseInt(u32, place[0..end], 10) catch break :blk "";
        break :blk key_at(bytes, number);
    } else "";
    if (key.len == 0) return detail;
    return arena.print("{s} (key {s})", .{ detail, key });
}

/// What is wrong with an override text, for a person; null: nothing.
fn text_fault(arena: Allocator, id: texts.Id, text: []const u8) Allocator.Error!?[]const u8 {
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return "the text is empty";
    const pointer = id == texts.id_of(.tools, .codemode_pointer);
    const bytes_max = if (pointer) POINTER_BYTES_MAX else TEXT_BYTES_MAX;
    if (text.len > bytes_max) return try arena.print(
        "the text has {d} bytes; the limit is {d}",
        .{ text.len, bytes_max },
    );
    if (!std.unicode.utf8ValidateSlice(text)) return "the text is not UTF-8";
    if (texts.placeholder_fault(id, text)) |fault| return switch (fault) {
        .unknown => |name| try arena.print("unknown placeholder %{{{s}}}", .{name}),
        .missing => |name| try arena.print("missing placeholder %{{{s}}}", .{name}),
    };
    return description.override_fault(arena, id, text);
}

/// The key of a line `.key = ...`; empty for another line.
fn key_of(line: []const u8) []const u8 {
    var rest = std.mem.trimStart(u8, line, " \t{.");
    if (std.mem.startsWith(u8, rest, "@\"")) rest = rest[2..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) end += 1;
    const after = std.mem.trimStart(u8, rest[end..], " \t\"");
    return if (std.mem.startsWith(u8, after, "=")) rest[0..end] else "";
}

/// The last key at or before line `number`.
fn key_at(bytes: []const u8, number: u32) []const u8 {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var key: []const u8 = "";
    var at: u32 = 1;
    while (lines.next()) |line| : (at += 1) {
        if (at > number) break;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "\\\\")) continue;
        const found = key_of(line);
        if (found.len > 0) key = found;
    }
    return key;
}

/// The line of `key` in the file; 1 when a line holds more than one key.
fn key_line(bytes: []const u8, key: []const u8) u32 {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var at: u32 = 1;
    while (lines.next()) |line| : (at += 1) {
        if (std.mem.eql(u8, key_of(line), key)) return at;
    }
    return 1;
}

/// The first `name{` of `text` that is no function of the codemode API: neither the signature
/// table nor an embedded text has it.
fn unknown_call(text: []const u8) ?[]const u8 {
    var calls: Calls = .{ .text = text };
    while (calls.next()) |name| {
        if (help.SIGNATURES.has(name)) continue;
        if (!embedded_call(name)) return name;
    }
    return null;
}

fn embedded_call(name: []const u8) bool {
    for (0..texts.COUNT) |index| {
        var calls: Calls = .{ .text = texts.raw(@fromBackingInt(@intCast(index))) };
        while (calls.next()) |known| if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

/// The names of `text` with a `{` directly after them.
const Calls = struct {
    text: []const u8,
    index: usize = 0,

    fn next(calls: *Calls) ?[]const u8 {
        while (std.mem.findScalarPos(u8, calls.text, calls.index, '{')) |brace| {
            calls.index = brace + 1;
            var start = brace;
            while (start > 0 and is_name(calls.text[start - 1])) start -= 1;
            const name = calls.text[start..brace];
            if (name.len == 0 or !std.ascii.isAlphabetic(name[0])) continue;
            if (start > 0 and calls.text[start - 1] == ':') continue;
            return name;
        }
        return null;
    }

    fn is_name(byte: u8) bool {
        return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '.';
    }
};

/// The prompt overrides that a session started with, kept in its session.db: a restart gives the
/// same texts, so the provider's cache stays valid.
pub const PromptPin = union(enum) {
    pub const KEY = "x-ymir/prompts";

    kept: []const texts.Override,
    none,
    /// The db did not open or read: `store` finds out whether it holds a pin.
    unread,

    pub fn read(arena: Allocator, io: std.Io, path: []const u8) Allocator.Error!PromptPin {
        std.Io.Dir.cwd().access(io, path, .{}) catch |err| {
            return if (err == error.FileNotFound) .none else .unread;
        };
        var refusal: store.Refusal = .{};
        var db = store.open(
            .session,
            try arena.dupeSentinel(u8, path, 0),
            .read_only,
            &refusal,
        ) catch return .unread;
        defer db.close();
        const value = row(arena, db) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .unread,
        };
        const overrides = try decode(arena, value orelse return .none);
        return if (overrides) |kept| .{ .kept = kept } else .none;
    }

    fn row(arena: Allocator, db: sqlite.Db) !?[]const u8 {
        var statement = try db.prepare("SELECT value FROM setting WHERE key = ?");
        defer statement.finalize();
        try statement.bind_text(1, KEY);
        if (!try statement.step()) return null;
        return try arena.dupe(u8, statement.column_text(0));
    }

    /// False: the db holds a pin that `read` did not get; this process has other texts.
    pub fn store_new(
        arena: Allocator,
        db: sqlite.Db,
        overrides: []const texts.Override,
        now_ms: i64,
    ) !bool {
        if (try row(arena, db)) |value| {
            if (try decode(arena, value) != null) return false;
        }
        var statement = try db.prepare(
            "INSERT OR REPLACE INTO setting (key, value, author, at) VALUES (?, ?, 'local', ?)",
        );
        defer statement.finalize();
        try statement.bind_text(1, KEY);
        try statement.bind_text(2, try encode(arena, overrides));
        try statement.bind_int(3, now_ms);
        _ = try statement.step();
        return true;
    }
};

/// The overrides of a session as one JSON text, for its store.
pub fn encode(
    arena: Allocator,
    overrides: []const texts.Override,
) Allocator.Error![]const u8 {
    const rows = try arena.alloc(Row, overrides.len);
    for (overrides, rows) |override, *row| row.* = .{
        .file = override.id.file(),
        .key = override.id.name(),
        .text = override.text,
    };
    return std.json.Stringify.valueAlloc(arena, rows, .{});
}

const Row = struct { file: texts.File, key: []const u8, text: []const u8 };

/// The overrides that `encode` kept. A text that this binary cannot use (another version wrote
/// it) is left out with a warning. Null: the value is no pin.
pub fn decode(arena: Allocator, value: []const u8) Allocator.Error!?[]const texts.Override {
    const rows = std.json.parseFromSliceLeaky(
        []const Row,
        arena,
        value,
        .{ .allocate = .alloc_always },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var out: std.ArrayList(texts.Override) = .empty;
    for (rows) |row| {
        const id = texts.find(row.file, row.key);
        if (id == null or texts.placeholder_fault(id.?, row.text) != null) {
            std.log.warn("prompts: the kept text {t}.{s} has no use here", .{ row.file, row.key });
            continue;
        }
        try out.append(arena, .{ .id = id.?, .text = row.text });
    }
    return out.items;
}
const testing = std.testing;

const TestTiers = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    sources: Sources,

    fn init(tiers: *TestTiers) !void {
        tiers.tmp = testing.tmpDir(.{});
        tiers.arena = .init(testing.allocator);
        const arena = tiers.arena.allocator();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const base = buffer[0..try tiers.tmp.dir.realPath(testing.io, &buffer)];
        tiers.sources = .{
            .root = try arena.print("{s}/project", .{base}),
            .home = try arena.print("{s}/home", .{base}),
            .store_path = try arena.print("{s}/plugins.db", .{base}),
        };
        try tiers.tmp.dir.createDirPath(testing.io, "project/" ++ REL_DIR);
        try tiers.tmp.dir.createDirPath(testing.io, "home/" ++ REL_DIR);
    }

    fn deinit(tiers: *TestTiers) void {
        tiers.arena.deinit();
        tiers.tmp.cleanup();
    }

    fn put(tiers: *TestTiers, path: []const u8, data: []const u8) !void {
        try tiers.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn load_ok(tiers: *TestTiers) !Loaded {
        return switch (try load(tiers.arena.allocator(), testing.io, tiers.sources)) {
            .ok => |loaded| loaded,
            .refused => |why| {
                std.debug.print("refused: {s}\n", .{why});
                return error.Refused;
            },
        };
    }

    fn expect_refused(tiers: *TestTiers, data: []const u8, parts: []const []const u8) !void {
        try tiers.put("home/" ++ REL_DIR ++ "/system.zon", data);
        const why = switch (try load(tiers.arena.allocator(), testing.io, tiers.sources)) {
            .ok => return error.Accepted,
            .refused => |why| why,
        };
        for (parts) |part| if (std.mem.find(u8, why, part) == null) {
            std.debug.print("no \"{s}\" in: {s}\n", .{ part, why });
            return error.WrongRefusal;
        };
    }
};

test "prompt overrides: the project's files need approval of their content, then win per key" {
    var tiers: TestTiers = undefined;
    try tiers.init();
    defer tiers.deinit();
    const arena = tiers.arena.allocator();
    const project = "project/" ++ REL_DIR ++ "/system.zon";
    try tiers.put(
        "home/" ++ REL_DIR ++ "/system.zon",
        ".{ .consult = \"user a\", .skills_head = \"user b\" }",
    );
    try tiers.put(project, ".{ .consult = \"project a\" }");

    const before = try tiers.load_ok();
    try testing.expectEqual(2, before.overrides.len);
    try testing.expect(std.mem.find(u8, before.notice, "ymir-server prompts trust --root") != null);

    try testing.expectEqual(1, (try trust(arena, testing.io, tiers.sources)).ok);
    const after = try tiers.load_ok();
    try testing.expectEqualStrings("", after.notice);
    try testing.expectEqual(3, after.overrides.len);
    try texts.install(arena, after.overrides);
    defer texts.reset();
    try testing.expectEqualStrings("project a", texts.get(.system, .consult));
    try testing.expectEqualStrings("user b", texts.get(.system, .skills_head));

    try tiers.put(project, ".{ .consult = \"project c\" }");
    const edited = try tiers.load_ok();
    try testing.expectEqual(2, edited.overrides.len);
    try testing.expect(edited.notice.len > 0);
}

test "prompt overrides: a fault names the file, the line and the key" {
    var tiers: TestTiers = undefined;
    try tiers.init();
    defer tiers.deinit();
    const arena = tiers.arena.allocator();
    const file = "home/" ++ REL_DIR ++ "/system.zon";
    try tiers.expect_refused(
        ".{\n    .no_such_key = \"x\",\n}",
        &.{ file ++ ":2", "no_such_key" },
    );
    try tiers.expect_refused(".{\n    .consult = 4,\n}", &.{ file ++ ":2", "consult" });
    try tiers.expect_refused(
        ".{\n    .consult = \" \",\n}",
        &.{ file ++ ":2: key consult", "empty" },
    );
    try tiers.expect_refused(
        ".{\n    .consult = \"a %{nothing} b\",\n}",
        &.{ file ++ ":2: key consult", "unknown placeholder %{nothing}" },
    );
    const long: [TEXT_BYTES_MAX + 1]u8 = @splat('x');
    try tiers.expect_refused(
        try arena.print(".{{\n    .consult = \"{s}\",\n}}", .{long}),
        &.{ file ++ ":2: key consult", "limit" },
    );
    const spaces: [FILE_BYTES_MAX + 1]u8 = @splat(' ');
    try tiers.expect_refused(&spaces, &.{ file, "byte limit" });
}

test "prompt overrides: the embedded files pass the check of an override file" {
    var tiers: TestTiers = undefined;
    try tiers.init();
    defer tiers.deinit();
    const arena = tiers.arena.allocator();
    for (std.enums.values(texts.File)) |file| try tiers.put(
        try arena.print("home/" ++ REL_DIR ++ "/{t}.zon", .{file}),
        texts.source(file),
    );
    const found = switch (try check(arena, testing.io, tiers.sources, .user)) {
        .ok => |found| found,
        .refused => |why| {
            std.debug.print("refused: {s}\n", .{why});
            return error.Refused;
        },
    };
    try testing.expectEqual(texts.COUNT, found.len);
    const kept = (try decode(arena, try encode(arena, found))).?;
    for (found, kept) |override, copy| {
        try testing.expectEqual(override.id, copy.id);
        try testing.expectEqualStrings(override.text, copy.text);
    }
    try testing.expectEqualStrings("no_such", unknown_call("use no_such{} now").?);
}
test "prompt overrides: load refuses an unknown codemode function in a user prompt file" {
    var tiers: TestTiers = undefined;
    try tiers.init();
    defer tiers.deinit();
    const file = "home/" ++ REL_DIR ++ "/system.zon";
    try tiers.expect_refused(
        ".{\n    .consult = \"call bogus{} now\",\n}",
        &.{ file ++ ":2: key consult", "bogus{} is no codemode function" },
    );
}
