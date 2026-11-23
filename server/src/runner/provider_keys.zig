//! The provider keys of a session: the process environment and ymir's env file in the state
//! root. A key that the shell sets wins over the file's; `x-ymir/providers/key` writes and
//! removes the file's key, and the next model selection reads it.

const std = @import("std");
const builtin = @import("builtin");
const secret_mask = @import("../agent/secret_mask.zig");

const Environ = std.process.Environ;

/// Where the value of a key comes from.
pub const Source = enum(u8) { none, shell, file };

/// The most bytes of ymir's env file that are read; a larger file gives no values.
pub const FILE_BYTES_MAX: usize = 64 << 10;
/// The most bytes of one key.
pub const KEY_BYTES_MAX: usize = 4096;

pub const SetError = error{ OutOfMemory, FileSystem };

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
        const cwd = std.Io.Dir.cwd();
        const text = cwd.readFileAlloc(io, path, memory, .limited(FILE_BYTES_MAX)) catch "";
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const entry = secret_mask.env_entry(line) orelse continue;
            if (!Environ.Map.validateKeyForPut(entry.name)) continue;
            if (set_in(shell, entry.name)) continue;
            try env.put(entry.name, entry.value);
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

    /// Writes `NAME=value` to the env file, or removes the name's lines when `value` is null;
    /// the file's other lines stay. A name that the shell sets keeps the shell's value.
    pub fn set(
        keys: *Keys,
        scratch: std.mem.Allocator,
        name: []const u8,
        value: ?[]const u8,
    ) SetError!void {
        std.debug.assert(Environ.Map.validateKeyForPut(name));
        if (value) |key| std.debug.assert(valid_key(key));
        const cwd = std.Io.Dir.cwd();
        const limit: std.Io.Limit = .limited(FILE_BYTES_MAX);
        const old = cwd.readFileAlloc(keys.io, keys.path, scratch, limit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => "",
            else => return error.FileSystem,
        };
        const text = try edited(scratch, old, name, value);
        if (std.fs.path.dirname(keys.path)) |folder| {
            cwd.createDirPath(keys.io, folder) catch return error.FileSystem;
        }
        cwd.writeFile(keys.io, .{
            .sub_path = keys.path,
            .data = text,
            .flags = .{ .permissions = OWNER_ONLY },
        }) catch return error.FileSystem;
        if (!set_in(keys.shell, name)) {
            if (value) |key| {
                try keys.env.put(name, key);
            } else _ = keys.env.swapRemove(name);
        }
        keys.generation +%= 1;
    }
};

/// A new env file: only the user reads and writes it.
const OWNER_ONLY: std.Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    .fromMode(0o600);

fn set_in(env: *const Environ.Map, name: []const u8) bool {
    const value = env.get(name) orelse return false;
    return value.len > 0;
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

/// The env file `old` with the lines of `name` left out and, when `value` is set, the line
/// `name=value` at its end.
fn edited(
    scratch: std.mem.Allocator,
    old: []const u8,
    name: []const u8,
    value: ?[]const u8,
) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    const w = &out.writer;
    var lines = std.mem.splitScalar(u8, old, '\n');
    while (lines.next()) |line| {
        if (lines.peek() == null and line.len == 0) break;
        if (secret_mask.env_entry(line)) |entry| {
            if (std.mem.eql(u8, entry.name, name)) continue;
        }
        w.print("{s}\n", .{line}) catch return error.OutOfMemory;
    }
    if (value) |key| w.print("{s}={s}\n", .{ name, key }) catch return error.OutOfMemory;
    return out.written();
}

const testing = std.testing;

test "provider keys: the shell wins; set writes the file's line, remove drops it, other lines stay" {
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
    try testing.expectEqualStrings("# mine\nOPENAI_API_KEY=sk-file\n" ++
        "export GROQ_API_KEY=\"gq-file\"\nANTHROPIC_API_KEY=sk-ant-new\n", written);

    // A key the shell sets: the file changes, the shell's value stays in force.
    try keys.set(arena, "GROQ_API_KEY", null);
    try testing.expectEqual(Source.shell, keys.source("GROQ_API_KEY"));
    try testing.expectEqualStrings("gq-shell", keys.env.get("GROQ_API_KEY").?);
    try keys.set(arena, "OPENAI_API_KEY", null);
    try testing.expectEqual(Source.none, keys.source("OPENAI_API_KEY"));
    try testing.expect(keys.env.get("OPENAI_API_KEY") == null);
    const removed = try tmp.dir.readFile(io, "env", &read_buffer);
    try testing.expectEqualStrings("# mine\nANTHROPIC_API_KEY=sk-ant-new\n", removed);
}

test "provider keys: a key is printable ASCII on one line, with no space or quote" {
    try testing.expect(valid_key("sk-ant-api03_AbC.9"));
    try testing.expect(!valid_key(""));
    try testing.expect(!valid_key("sk ant"));
    try testing.expect(!valid_key("sk\nant"));
    try testing.expect(!valid_key("sk\"ant"));
    try testing.expect(!valid_key("sk'ant"));
}
