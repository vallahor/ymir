//! The provider keys of a session: the process environment and ymir's env file in the state
//! root. A key that the shell sets wins over the file's; `x-ymir/providers/key` writes and
//! removes the file's key, and the next model selection reads it.

const std = @import("std");
const env_file = @import("env_file.zig");
const credential_pool = @import("../providers/credential_pool.zig");

const Environ = std.process.Environ;

/// Where the value of a key comes from.
pub const Source = enum(u8) { none, shell, file };

/// The most bytes of one key.
pub const KEY_BYTES_MAX: usize = 4096;

pub const SetError = env_file.WriteError;

pub const Keys = struct {
    io: std.Io,
    /// The process environment.
    shell: *const Environ.Map,
    /// The path of ymir's env file.
    path: []const u8,
    /// The process environment with the env file's names that the shell does not set. The map
    /// takes its memory from `arena`, which frees nothing before `deinit`: a selected model
    /// keeps its key while a change replaces it.
    env: Environ.Map,
    arena: *std.heap.ArenaAllocator,
    /// Each change adds one: a model selection with an older generation selects again.
    generation: u32 = 0,

    /// Reads the env file at `path`; a file that does not read gives no values.
    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        shell: *const Environ.Map,
        path: []const u8,
    ) error{OutOfMemory}!Keys {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        errdefer gpa.destroy(arena);
        arena.* = .init(gpa);
        errdefer arena.deinit();
        const memory = arena.allocator();
        var env = try shell.clone(memory);
        const values = try env_file.load(memory, io, path);
        for (values.keys(), values.values()) |name, value| {
            if (!Environ.Map.validateKeyForPut(name)) continue;
            if (set_in(shell, name)) continue;
            try env.put(name, value);
        }
        return .{ .io = io, .shell = shell, .path = path, .env = env, .arena = arena };
    }

    pub fn deinit(keys: *Keys) void {
        const gpa = keys.arena.child_allocator;
        keys.arena.deinit();
        gpa.destroy(keys.arena);
        keys.* = undefined;
    }

    /// Where the value of the variable `name` comes from.
    pub fn source(keys: *const Keys, name: []const u8) Source {
        if (name.len == 0) return .none;
        if (set_in(keys.shell, name)) return .shell;
        if (set_in(&keys.env, name)) return .file;
        return .none;
    }

    /// Writes `NAME=value` to the env file, or removes the name when `value` is null, under the
    /// env lock; the file's other keys stay. A name that the shell sets keeps the shell's value.
    pub fn set(
        keys: *Keys,
        scratch: std.mem.Allocator,
        name: []const u8,
        value: ?[]const u8,
    ) SetError!void {
        std.debug.assert(Environ.Map.validateKeyForPut(name));
        if (value) |key| std.debug.assert(valid_key(key));
        _ = try env_file.write(scratch, keys.io, keys.path, &.{.{ .name = name, .value = value }});
        if (!set_in(keys.shell, name)) {
            if (value) |key| {
                try keys.env.put(name, key);
            } else _ = keys.env.swapRemove(name);
        }
        keys.generation +%= 1;
    }

    /// Writes `changes` to the env file in one write, under the env lock; a null or empty value
    /// removes the name. The caller checks that each value fits on one line.
    pub fn write(
        keys: *Keys,
        scratch: std.mem.Allocator,
        changes: []const env_file.Change,
    ) SetError!void {
        std.debug.assert(changes.len <= env_file.CHANGES_MAX);
        _ = try env_file.write(scratch, keys.io, keys.path, changes);
        for (changes) |change| {
            if (set_in(keys.shell, change.name)) continue;
            const value = change.value orelse "";
            if (value.len > 0) {
                try keys.env.put(change.name, value);
            } else _ = keys.env.swapRemove(change.name);
        }
        keys.generation +%= 1;
    }

    /// Removes `names` from the env file in one write, under the env lock.
    pub fn remove(
        keys: *Keys,
        scratch: std.mem.Allocator,
        names: []const []const u8,
    ) SetError!void {
        var changes: [env_file.CHANGES_MAX]env_file.Change = undefined;
        std.debug.assert(names.len <= changes.len);
        for (names, changes[0..names.len]) |name, *change| {
            change.* = .{ .name = name, .value = null };
        }
        _ = try env_file.write(scratch, keys.io, keys.path, changes[0..names.len]);
        for (names) |name| {
            if (!set_in(keys.shell, name)) _ = keys.env.swapRemove(name);
        }
        keys.generation +%= 1;
    }

    /// Reads `names` from the env file again, after another writer (a sign-in) changed them.
    pub fn reload(
        keys: *Keys,
        scratch: std.mem.Allocator,
        names: []const []const u8,
    ) error{OutOfMemory}!void {
        const values = try env_file.load(scratch, keys.io, keys.path);
        for (names) |name| {
            if (set_in(keys.shell, name)) continue;
            if (values.get(name)) |value| {
                try keys.env.put(name, value);
            } else _ = keys.env.swapRemove(name);
        }
        keys.generation +%= 1;
    }
};

fn set_in(env: *const Environ.Map, name: []const u8) bool {
    const value = env.get(name) orelse return false;
    return value.len > 0;
}

/// Maximum keys imported for one provider from multi-key or numbered env variables.
pub const MULTI_KEYS_MAX: u32 = 32;

pub const PoolImportError = credential_pool.Error || error{
    InvalidKey,
    TooManyKeys,
};

/// Mapping of single-key, comma-separated, and numbered env variables into a credential pool.
pub const PoolImportOptions = struct {
    provider: []const u8,
    /// Single-key variable name, e.g. `"ANTHROPIC_API_KEY"`.
    single_env: []const u8 = "",
    /// Comma-separated multi-key variable name, e.g. `"ANTHROPIC_API_KEYS"`.
    multi_env: []const u8 = "",
    /// Prefix for numbered variables (`<prefix>1`, `<prefix>2`, ...), e.g. `"ANTHROPIC_API_KEY_"`.
    numbered_prefix: []const u8 = "",
    /// Optional batch assigned to imported slots (empty for ungrouped).
    batch: []const u8 = "",
    /// Priority for the first imported key; subsequent keys increment by 1.
    base_priority: i32 = 0,
};

/// Parses a comma-separated list of API keys into `out`, validating each key with `valid_key`.
pub fn parse_key_list(
    raw: []const u8,
    out: [][]const u8,
) error{ InvalidKey, TooManyKeys }!usize {
    var count: usize = 0;
    var iter = std.mem.splitScalar(u8, raw, ',');
    while (iter.next()) |part| {
        const key = std.mem.trim(u8, part, " \t\r\n");
        if (key.len == 0) continue;
        if (!valid_key(key)) return error.InvalidKey;
        if (count >= out.len) return error.TooManyKeys;
        out[count] = key;
        count += 1;
    }
    return count;
}

/// Imports single-key, comma-separated (`*_API_KEYS`), and numbered (`*_API_KEY_1..N`) entries
/// from `keys.env` into `pool` without breaking existing single-key callers.
/// Identical key values are deduplicated while preserving priority order.
pub fn import_to_pool(
    keys: *const Keys,
    pool: *credential_pool.CredentialPool,
    options: PoolImportOptions,
) PoolImportError!u32 {
    if (options.provider.len == 0 or
        options.provider.len > credential_pool.PROVIDER_BYTES_MAX)
    {
        return error.InvalidSlot;
    }
    var seen: [MULTI_KEYS_MAX][]const u8 = undefined;
    var seen_len: usize = 0;
    var imported: u32 = 0;
    var id_buf: [credential_pool.ID_BYTES_MAX]u8 = undefined;
    var label_buf: [credential_pool.LABEL_BYTES_MAX]u8 = undefined;

    if (options.single_env.len > 0) {
        if (keys.env.get(options.single_env)) |raw| {
            const key = std.mem.trim(u8, raw, " \t\r\n");
            if (key.len > 0) {
                if (!valid_key(key)) return error.InvalidKey;
                const slot_id = std.fmt.bufPrint(&id_buf, "{s}:default", .{options.provider}) catch
                    return error.KeyTooLong;
                try pool.upsert_slot(.{
                    .id = slot_id,
                    .provider = options.provider,
                    .kind = .api_key,
                    .batch = options.batch,
                    .label = "default",
                    .secret_ref = key,
                    .priority = options.base_priority + @as(i32, @intCast(imported)),
                });
                seen[seen_len] = key;
                seen_len += 1;
                imported += 1;
            }
        }
    }

    if (options.multi_env.len > 0) {
        if (keys.env.get(options.multi_env)) |raw| {
            var parsed: [MULTI_KEYS_MAX][]const u8 = undefined;
            const n = try parse_key_list(raw, &parsed);
            for (parsed[0..n], 0..) |key, idx| {
                if (contains_key(seen[0..seen_len], key)) continue;
                if (seen_len >= MULTI_KEYS_MAX) return error.TooManyKeys;
                const slot_id = std.fmt.bufPrint(
                    &id_buf,
                    "{s}:key-{d}",
                    .{ options.provider, idx + 1 },
                ) catch return error.KeyTooLong;
                const label = std.fmt.bufPrint(&label_buf, "key-{d}", .{idx + 1}) catch
                    return error.KeyTooLong;
                try pool.upsert_slot(.{
                    .id = slot_id,
                    .provider = options.provider,
                    .kind = .api_key,
                    .batch = options.batch,
                    .label = label,
                    .secret_ref = key,
                    .priority = options.base_priority + @as(i32, @intCast(imported)),
                });
                seen[seen_len] = key;
                seen_len += 1;
                imported += 1;
            }
        }
    }

    if (options.numbered_prefix.len > 0) {
        var name_buf: [128]u8 = undefined;
        var idx: u32 = 1;
        while (idx <= MULTI_KEYS_MAX) : (idx += 1) {
            const env_name = std.fmt.bufPrint(
                &name_buf,
                "{s}{d}",
                .{ options.numbered_prefix, idx },
            ) catch return error.KeyTooLong;
            const raw = keys.env.get(env_name) orelse continue;
            const key = std.mem.trim(u8, raw, " \t\r\n");
            if (key.len == 0) continue;
            if (!valid_key(key)) return error.InvalidKey;
            if (contains_key(seen[0..seen_len], key)) continue;
            if (seen_len >= MULTI_KEYS_MAX) return error.TooManyKeys;
            const slot_id = std.fmt.bufPrint(
                &id_buf,
                "{s}:num-{d}",
                .{ options.provider, idx },
            ) catch return error.KeyTooLong;
            const label = std.fmt.bufPrint(&label_buf, "num-{d}", .{idx}) catch
                return error.KeyTooLong;
            try pool.upsert_slot(.{
                .id = slot_id,
                .provider = options.provider,
                .kind = .api_key,
                .batch = options.batch,
                .label = label,
                .secret_ref = key,
                .priority = options.base_priority + @as(i32, @intCast(imported)),
            });
            seen[seen_len] = key;
            seen_len += 1;
            imported += 1;
        }
    }

    return imported;
}

fn contains_key(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// A key the env file can hold on one line: printable ASCII with no space or quote.
pub fn valid_key(key: []const u8) bool {
    if (key.len == 0 or key.len > KEY_BYTES_MAX) return false;
    for (key) |c| switch (c) {
        '!', '#'...'&', '('...'~' => {},
        else => return false,
    };
    return true;
}

const testing = std.testing;

test "provider keys: the shell wins; set writes the file's key, remove drops it, other keys stay" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{
        .sub_path = "env",
        .data = "# mine\nOPENAI_API_KEY=sk-file\nexport GROQ_API_KEY=\"gq-file\"\n",
    });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: Environ.Map = .init(gpa);
    defer shell.deinit();
    try shell.put("GROQ_API_KEY", "gq-shell");
    var keys: Keys = try .init(gpa, io, &shell, path);
    defer keys.deinit();
    try testing.expectEqual(Source.file, keys.source("OPENAI_API_KEY"));
    try testing.expectEqual(Source.shell, keys.source("GROQ_API_KEY"));
    try testing.expectEqual(Source.none, keys.source("ANTHROPIC_API_KEY"));
    try testing.expectEqualStrings("sk-file", keys.env.get("OPENAI_API_KEY").?);
    try testing.expectEqualStrings("gq-shell", keys.env.get("GROQ_API_KEY").?);

    try keys.set(arena, "ANTHROPIC_API_KEY", "sk-ant-new");
    try testing.expectEqual(Source.file, keys.source("ANTHROPIC_API_KEY"));
    try testing.expectEqualStrings("sk-ant-new", keys.env.get("ANTHROPIC_API_KEY").?);
    try testing.expectEqual(1, keys.generation);
    var read_buffer: [256]u8 = undefined;
    const written = try tmp.dir.readFile(io, "env", &read_buffer);
    try testing.expectEqualStrings(env_file.HEADER ++ "ANTHROPIC_API_KEY=sk-ant-new\n" ++
        "GROQ_API_KEY=gq-file\nOPENAI_API_KEY=sk-file\n", written);

    // A key the shell sets: the file changes, the shell's value stays in force.
    try keys.set(arena, "GROQ_API_KEY", null);
    try testing.expectEqual(Source.shell, keys.source("GROQ_API_KEY"));
    try testing.expectEqualStrings("gq-shell", keys.env.get("GROQ_API_KEY").?);
    try keys.set(arena, "OPENAI_API_KEY", null);
    try testing.expectEqual(Source.none, keys.source("OPENAI_API_KEY"));
    try testing.expect(keys.env.get("OPENAI_API_KEY") == null);
    const removed = try tmp.dir.readFile(io, "env", &read_buffer);
    try testing.expectEqualStrings(env_file.HEADER ++ "ANTHROPIC_API_KEY=sk-ant-new\n", removed);
}

test "provider keys: remove drops names in one write; reload reads another writer's names" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "env", .data = "A_KEY=a\nB_KEY=b\nC_KEY=c\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: Environ.Map = .init(gpa);
    defer shell.deinit();
    try shell.put("B_KEY", "b-shell");
    var keys: Keys = try .init(gpa, io, &shell, path);
    defer keys.deinit();
    try keys.remove(arena, &.{ "A_KEY", "B_KEY" });
    try testing.expectEqual(1, keys.generation);
    try testing.expect(keys.env.get("A_KEY") == null);
    // The shell's value stays in force.
    try testing.expectEqualStrings("b-shell", keys.env.get("B_KEY").?);
    var read_buffer: [256]u8 = undefined;
    const removed = try tmp.dir.readFile(io, "env", &read_buffer);
    try testing.expectEqualStrings(env_file.HEADER ++ "C_KEY=c\n", removed);

    // Another writer adds A_KEY, changes B_KEY and removes C_KEY.
    _ = try env_file.write(arena, io, path, &.{
        .{ .name = "A_KEY", .value = "a2" },
        .{ .name = "B_KEY", .value = "b2" },
        .{ .name = "C_KEY", .value = null },
    });
    try testing.expectEqualStrings("c", keys.env.get("C_KEY").?);
    try keys.reload(arena, &.{ "A_KEY", "B_KEY", "C_KEY" });
    try testing.expectEqual(2, keys.generation);
    try testing.expectEqualStrings("a2", keys.env.get("A_KEY").?);
    try testing.expectEqualStrings("b-shell", keys.env.get("B_KEY").?);
    try testing.expect(keys.env.get("C_KEY") == null);
}

test "provider keys: a key is printable ASCII on one line, with no space or quote" {
    try testing.expect(valid_key("sk-ant-api03_AbC.9"));
    try testing.expect(!valid_key(""));
    try testing.expect(!valid_key("sk ant"));
    try testing.expect(!valid_key("sk\nant"));
    try testing.expect(!valid_key("sk\"ant"));
    try testing.expect(!valid_key("sk'ant"));
}

test "provider keys: multi-key and numbered env import preserves single-key and deduplicates" {
    // no reference test: new multi-key and 5h-window rotation feature
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.writeFile(io, .{
        .sub_path = "env",
        .data = "ANTHROPIC_API_KEY=sk-ant-1\n" ++
            "ANTHROPIC_API_KEYS=sk-ant-1,sk-ant-2,sk-ant-3\n" ++
            "ANTHROPIC_API_KEY_1=sk-ant-4\n",
    });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ base, "env" });
    var shell: Environ.Map = .init(gpa);
    defer shell.deinit();
    var keys: Keys = try .init(gpa, io, &shell, path);
    defer keys.deinit();

    // Backward-compatible single-key lookup is untouched.
    try testing.expectEqualStrings("sk-ant-1", keys.env.get("ANTHROPIC_API_KEY").?);

    var pool: credential_pool.CredentialPool = try .open_memory();
    defer pool.deinit();
    const count = try import_to_pool(&keys, &pool, .{
        .provider = "anthropic",
        .single_env = "ANTHROPIC_API_KEY",
        .multi_env = "ANTHROPIC_API_KEYS",
        .numbered_prefix = "ANTHROPIC_API_KEY_",
        .batch = "impl-medium",
    });
    try testing.expectEqual(@as(u32, 4), count);

    const slots = try pool.list_slots(gpa, "anthropic");
    defer credential_pool.free_slots(gpa, slots);
    try testing.expectEqual(@as(usize, 4), slots.len);
    try testing.expectEqualStrings("anthropic:default", slots[0].id);
    try testing.expectEqualStrings("sk-ant-1", slots[0].secret_ref);
    try testing.expectEqualStrings("impl-medium", slots[0].batch);
    try testing.expectEqualStrings("sk-ant-2", slots[1].secret_ref);
    try testing.expectEqualStrings("sk-ant-3", slots[2].secret_ref);
    try testing.expectEqualStrings("sk-ant-4", slots[3].secret_ref);

    // Invalid key in comma-separated list returns error.InvalidKey.
    var parsed: [4][]const u8 = undefined;
    try testing.expectError(error.InvalidKey, parse_key_list("sk-good, bad key", &parsed));
}
