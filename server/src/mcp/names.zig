//! The names of MCP tools in the one tool catalog: `mcp__<server>__<tool>`. A name part is
//! kept as it is when it is a safe identifier; else both parts become their FNV-1a 64 hashes in
//! hex. So every name is bounded, deterministic, and splits back into its server and tool at
//! the first `__` (the policy action `mcp server/tool` reads it that way). The `mcp__` name
//! space belongs to the MCP client: a plugin cannot claim it.

const std = @import("std");

pub const PREFIX = "mcp__";
pub const SEPARATOR = "__";
/// The most bytes of one kept name part.
pub const PART_BYTES_MAX = 57;
pub const NAME_BYTES_MAX = PREFIX.len + PART_BYTES_MAX + SEPARATOR.len + PART_BYTES_MAX;
const HASH_HEX = 16;

comptime {
    std.debug.assert(HASH_HEX <= PART_BYTES_MAX);
}

pub const Name = struct {
    buffer: [NAME_BYTES_MAX]u8 = undefined,
    len: u8 = 0,

    pub fn slice(name: *const Name) []const u8 {
        return name.buffer[0..name.len];
    }
};

/// A part stays as it is: `[A-Za-z0-9_]`, 1 to 57 bytes, no `__`, and no `_` at either end
/// (an end `_` next to the separator would move the first `__`).
pub fn safe_part(part: []const u8) bool {
    if (part.len == 0 or part.len > PART_BYTES_MAX) return false;
    if (part[0] == '_' or part[part.len - 1] == '_') return false;
    if (std.mem.find(u8, part, SEPARATOR) != null) return false;
    for (part) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '_' => {},
        else => return false,
    };
    return true;
}

/// The catalog name of `tool` on `server`.
pub fn of(server: []const u8, tool: []const u8) Name {
    var name: Name = .{};
    var writer: std.Io.Writer = .fixed(&name.buffer);
    if (safe_part(server) and safe_part(tool)) {
        writer.print(PREFIX ++ "{s}" ++ SEPARATOR ++ "{s}", .{ server, tool }) catch unreachable;
    } else {
        const server_hash = std.hash.Fnv1a_64.hash(server);
        const tool_hash = std.hash.Fnv1a_64.hash(tool);
        writer.print(
            PREFIX ++ "{x:0>16}" ++ SEPARATOR ++ "{x:0>16}",
            .{ server_hash, tool_hash },
        ) catch unreachable;
    }
    name.len = @intCast(writer.end);
    return name;
}

pub fn is_mcp(name: []const u8) bool {
    return std.mem.startsWith(u8, name, PREFIX);
}

pub const ClaimError = error{McpNameSpace};

/// A plugin tool name must stay outside the MCP name space.
pub fn plugin_claim(name: []const u8) ClaimError!void {
    if (is_mcp(name)) return error.McpNameSpace;
}

const testing = std.testing;

test "mcp names: bounded deterministic identifiers" {
    const plain = of("files", "read_file");
    try testing.expectEqualStrings("mcp__files__read_file", plain.slice());
    // The same input gives the same name.
    try testing.expectEqualStrings(plain.slice(), of("files", "read_file").slice());
    // An unsafe part hashes both parts; the result is bounded and still splits at `__`.
    const unsafe = of("my server", "read");
    try testing.expectEqual(
        @as(usize, PREFIX.len + HASH_HEX + SEPARATOR.len + HASH_HEX),
        unsafe.slice().len,
    );
    try testing.expectEqualStrings(unsafe.slice(), of("my server", "read").slice());
    try testing.expect(!std.mem.eql(u8, unsafe.slice(), of("my server", "write").slice()));
    // A part with `__`, an end `_`, an empty part and a part over 57 bytes are not kept.
    const long: [PART_BYTES_MAX + 1]u8 = @splat('a');
    for ([_][2][]const u8{
        .{ "a__b", "t" },
        .{ "a_", "t" },
        .{ "s", "_t" },
        .{ "", "t" },
        .{ "s", &long },
    }) |pair| {
        const name = of(pair[0], pair[1]);
        try testing.expect(name.slice().len <= NAME_BYTES_MAX);
        try testing.expect(std.mem.find(u8, name.slice(), pair[0]) == null or pair[0].len == 0);
        try testing.expectEqual(
            @as(usize, PREFIX.len + HASH_HEX + SEPARATOR.len + HASH_HEX),
            name.slice().len,
        );
    }
    // The longest kept name fits the bound.
    const part: [PART_BYTES_MAX]u8 = @splat('b');
    try testing.expectEqual(@as(usize, NAME_BYTES_MAX), of(&part, &part).slice().len);
}

test "mcp names: plugins cannot claim the MCP name space" {
    try testing.expectError(error.McpNameSpace, plugin_claim("mcp__files__read"));
    try testing.expectError(error.McpNameSpace, plugin_claim("mcp__"));
    try plugin_claim("files_read");
    try plugin_claim("my_mcp__tool");
}
