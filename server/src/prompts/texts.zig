//! The model prompts as data. Each `<file>.zon` beside this module holds the embedded texts of
//! one area; its field names are the closed set of keys. An override file
//! (`overrides.zig`) has the same schema and sets only the keys it changes.
//!
//! A text may hold placeholders: `%{file.key}` includes another text, `%{name}` is a value the
//! caller of `render` gives. The embedded text of a key defines its closed placeholder set: an
//! override holds exactly the same names, so an include can never form a new cycle.
//!
//! A runner serves one session: it calls `install` once at start, before the first request, and
//! every later read is a memory read. Without `install` the texts are the embedded ones.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const assert = std.debug.assert;

pub const File = enum {
    system,
    codemode,
    examples,
    guides,
    topics,
    tools,
    specializations,
};

const SOURCES = .{
    .system = @import("system.zon"),
    .codemode = @import("codemode.zon"),
    .examples = @import("examples.zon"),
    .guides = @import("guides.zon"),
    .topics = @import("topics.zon"),
    .tools = @import("tools.zon"),
    .specializations = @import("specializations.zon"),
};

/// The embedded file itself, comments included: what `prompts export` writes.
pub fn source(file: File) []const u8 {
    return switch (file) {
        inline else => |tag| @embedFile(@tagName(tag) ++ ".zon"),
    };
}

/// The closed key set of one file.
pub fn Key(comptime file: File) type {
    @setEvalBranchQuota(100_000);
    return std.meta.FieldEnum(@TypeOf(@field(SOURCES, @tagName(file))));
}

/// The number of texts in all files.
pub const COUNT: u16 = count: {
    @setEvalBranchQuota(100_000);
    var total: u16 = 0;
    for (std.enums.values(File)) |file| total += std.enums.values(Key(file)).len;
    break :count total;
};

/// One text of any file: an index into the tables below.
pub const Id = enum(u16) {
    _,

    pub fn file(id: Id) File {
        return FILES[@backingInt(id)];
    }

    pub fn name(id: Id) []const u8 {
        return NAMES[@backingInt(id)];
    }
};

const FIRST = first: {
    @setEvalBranchQuota(100_000);
    var out: std.enums.EnumArray(File, u16) = undefined;
    var total: u16 = 0;
    for (std.enums.values(File)) |file| {
        out.set(file, total);
        total += std.enums.values(Key(file)).len;
    }
    break :first out;
};

const FILES = files: {
    @setEvalBranchQuota(100_000);
    var out: [COUNT]File = undefined;
    for (std.enums.values(File)) |file| {
        for (std.enums.values(Key(file)), FIRST.get(file)..) |_, index| out[index] = file;
    }
    break :files out;
};

const NAMES = names: {
    @setEvalBranchQuota(100_000);
    var out: [COUNT][]const u8 = undefined;
    for (std.enums.values(File)) |file| {
        for (std.enums.values(Key(file)), FIRST.get(file)..) |key, index| {
            out[index] = @tagName(key);
        }
    }
    break :names out;
};

/// The embedded texts as written, with their placeholders.
const RAW = raw: {
    @setEvalBranchQuota(100_000);
    var out: [COUNT][]const u8 = undefined;
    for (std.enums.values(File)) |file| {
        const texts = @field(SOURCES, @tagName(file));
        for (std.enums.values(Key(file)), FIRST.get(file)..) |key, index| {
            out[index] = @field(texts, @tagName(key));
        }
    }
    break :raw out;
};

/// The embedded texts with their includes in place.
const EMBEDDED = embedded_texts: {
    @setEvalBranchQuota(10_000_000);
    var out: [COUNT][]const u8 = undefined;
    for (RAW, &out) |text, *slot| slot.* = expand_comptime(text, 0);
    break :embedded_texts out;
};

/// The most levels of includes: a text, its parts and their parts.
const INCLUDE_DEPTH_MAX = 4;

fn ref_hash_hex(text: []const u8) [4]u8 {
    var h: u32 = 2166136261;
    for (text) |b| {
        h ^= b;
        h *%= 16777619;
    }
    const folded: u16 = @truncate(h ^ (h >> 16));
    const hex = "0123456789abcdef";
    return .{
        hex[(folded >> 12) & 0xf],
        hex[(folded >> 8) & 0xf],
        hex[(folded >> 4) & 0xf],
        hex[folded & 0xf],
    };
}

fn expand_comptime(comptime text: []const u8, comptime depth: u8) []const u8 {
    comptime {
        if (depth > INCLUDE_DEPTH_MAX) @compileError("prompt includes are nested too deep");
        var out: []const u8 = "";
        var walk: Placeholders = .{ .text = text };
        var copied: usize = 0;
        while (walk.next()) |hole| {
            if (!hole.is_include()) continue;
            if (std.mem.cutPrefix(u8, hole.name, "hash.")) |target| {
                const id = find_name(target) orelse
                    @compileError("a prompt hashes an unknown text: " ++ hole.name);
                const resolved = expand_comptime(RAW[@backingInt(id)], depth + 1);
                const tag = ref_hash_hex(resolved);
                out = out ++ text[copied..hole.start] ++ tag;
                copied = hole.end;
                continue;
            }
            const id = find_name(hole.name) orelse
                @compileError("a prompt includes an unknown text: " ++ hole.name);
            out = out ++ text[copied..hole.start] ++
                expand_comptime(RAW[@backingInt(id)], depth + 1);
            copied = hole.end;
        }
        return if (copied == 0) text else out ++ text[copied..];
    }
}

/// The texts of this process, by `Id`.
var active: [COUNT][]const u8 = EMBEDDED;
/// An override is in force.
var installed = false;

pub fn id_of(comptime file: File, key: Key(file)) Id {
    return @fromBackingInt(@intCast(FIRST.get(file) + @backingInt(key)));
}

/// The text in force for this session.
pub fn get(comptime file: File, key: Key(file)) []const u8 {
    return active[@backingInt(id_of(file, key))];
}

/// The embedded text, whatever this session uses: for comptime checks and tests.
pub fn embedded(comptime file: File, comptime key: Key(file)) []const u8 {
    @setEvalBranchQuota(100_000);
    return comptime EMBEDDED[@backingInt(id_of(file, key))];
}

/// The text in force whose key is `prefix` and the name of `tag`.
pub fn get_tag(
    comptime file: File,
    comptime prefix: []const u8,
    comptime E: type,
    tag: E,
) []const u8 {
    @setEvalBranchQuota(100_000);
    return switch (tag) {
        inline else => |name| get(file, @field(Key(file), prefix ++ @tagName(name))),
    };
}

/// The embedded texts of an enum, by `prefix` and tag name.
pub fn embedded_array(
    comptime E: type,
    comptime file: File,
    comptime prefix: []const u8,
) std.enums.EnumArray(E, []const u8) {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: std.enums.EnumArray(E, []const u8) = undefined;
        for (std.enums.values(E)) |tag| {
            out.set(tag, embedded(file, @field(Key(file), prefix ++ @tagName(tag))));
        }
        return out;
    }
}

/// The text of `key` in `file` as the embedded file has it.
pub fn raw(id: Id) []const u8 {
    return RAW[@backingInt(id)];
}

pub fn find(file: File, key: []const u8) ?Id {
    const first = FIRST.get(file);
    for (NAMES[first..], FILES[first..], first..) |name, owner, index| {
        if (owner != file) return null;
        if (std.mem.eql(u8, name, key)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

/// The text that `file.key` names.
fn find_name(dotted: []const u8) ?Id {
    const file_name, const key = std.mem.cutScalar(u8, dotted, '.') orelse return null;
    const file = std.meta.stringToEnum(File, file_name) orelse return null;
    return find(file, key);
}

pub const Hole = struct {
    name: []const u8,
    start: usize,
    end: usize,

    pub fn is_include(hole: Hole) bool {
        return std.mem.findScalar(u8, hole.name, '.') != null;
    }
};

/// Iterates over the `%{name}` placeholders of a text.
pub const Placeholders = struct {
    text: []const u8,
    index: usize = 0,

    pub fn next(walk: *Placeholders) ?Hole {
        while (std.mem.findScalarPos(u8, walk.text, walk.index, '%')) |start| {
            walk.index = start + 1;
            if (!std.mem.startsWith(u8, walk.text[start..], "%{")) continue;
            var end = start + 2;
            while (end < walk.text.len) : (end += 1) switch (walk.text[end]) {
                'a'...'z', '0'...'9', '_', '.' => {},
                else => break,
            };
            if (end == walk.text.len or walk.text[end] != '}' or end == start + 2) continue;
            walk.index = end + 1;
            return .{ .name = walk.text[start + 2 .. end], .start = start, .end = end + 1 };
        }
        return null;
    }
};

/// The text in force for a tool whose embedded description is `default`: one key, or keys one
/// after the other (the edit tool). `default` itself for a tool with no key (a plugin or MCP
/// tool). Catalogs hold the embedded descriptions, so one call where a list leaves for the
/// model covers each of them.
pub fn tool_text(arena: Allocator, default: []const u8) Allocator.Error![]const u8 {
    if (!installed) return default;
    const first = FIRST.get(.tools);
    const count = comptime @typeInfo(Key(.tools)).@"enum".field_names.len;
    var out: std.ArrayList(u8) = .empty;
    var rest = default;
    while (rest.len > 0) {
        var best: ?usize = null;
        for (EMBEDDED[first..][0..count], first..) |text, index| {
            if (!std.mem.startsWith(u8, rest, text)) continue;
            if (best == null or text.len > EMBEDDED[best.?].len) best = index;
        }
        const index = best orelse return default;
        try out.appendSlice(arena, active[index]);
        rest = rest[EMBEDDED[index].len..];
    }
    return out.items;
}

fn has_hole(text: []const u8, name: []const u8) bool {
    var walk: Placeholders = .{ .text = text };
    while (walk.next()) |hole| if (std.mem.eql(u8, hole.name, name)) return true;
    return false;
}

pub const PlaceholderFault = union(enum) {
    unknown: []const u8,
    missing: []const u8,
};

/// The first placeholder in `text` that the key does not have, or that it needs and `text`
/// lacks. Null: the text fits the key.
pub fn placeholder_fault(id: Id, text: []const u8) ?PlaceholderFault {
    var given: Placeholders = .{ .text = text };
    while (given.next()) |hole| if (!has_hole(raw(id), hole.name)) return .{ .unknown = hole.name };
    var wanted: Placeholders = .{ .text = raw(id) };
    while (wanted.next()) |hole| if (!has_hole(text, hole.name)) return .{ .missing = hole.name };
    return null;
}

pub const Override = struct { id: Id, text: []const u8 };

/// Puts `overrides` in force for the rest of the process. The caller checked each text with
/// `placeholder_fault`; a later entry wins over an earlier one of the same key. `arena` lives
/// as long as the process uses the texts.
pub fn install(arena: Allocator, overrides: []const Override) Allocator.Error!void {
    var texts = RAW;
    for (overrides) |override| {
        assert(placeholder_fault(override.id, override.text) == null);
        texts[@backingInt(override.id)] = override.text;
    }
    // Each pass resolves one level: the sets of includes are the embedded ones, so the depth is
    // the one the compiler checked.
    for (0..INCLUDE_DEPTH_MAX + 1) |_| {
        const parts = texts;
        for (&texts) |*text| text.* = try expand(arena, text.*, &parts);
    }
    active = texts;
    installed = overrides.len > 0;
}

/// Puts the embedded texts in force again: for tests that call `install`.
pub fn reset() void {
    active = EMBEDDED;
    installed = false;
}

fn expand(
    arena: Allocator,
    text: []const u8,
    parts: *const [COUNT][]const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var walk: Placeholders = .{ .text = text };
    var copied: usize = 0;
    while (walk.next()) |hole| {
        if (!hole.is_include()) continue;
        if (std.mem.cutPrefix(u8, hole.name, "hash.")) |target| {
            const id = find_name(target).?;
            // Wait until the referenced body has no unresolved includes before hashing.
            if (has_include_hole(parts[@backingInt(id)])) continue;
            const tag = ref_hash_hex(parts[@backingInt(id)]);
            try out.appendSlice(arena, text[copied..hole.start]);
            try out.appendSlice(arena, &tag);
            copied = hole.end;
            continue;
        }
        const id = find_name(hole.name).?;
        if (has_include_hole(parts[@backingInt(id)])) continue;
        try out.appendSlice(arena, text[copied..hole.start]);
        try out.appendSlice(arena, parts[@backingInt(id)]);
        copied = hole.end;
    }
    if (copied == 0) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

fn has_include_hole(text: []const u8) bool {
    var walk: Placeholders = .{ .text = text };
    while (walk.next()) |hole| if (hole.is_include()) return true;
    return false;
}

/// One value of a placeholder.
pub const Value = struct { name: []const u8, text: []const u8 };

/// Writes `text` with each `%{name}` replaced by its value.
pub fn render(w: *Writer, text: []const u8, values: []const Value) Writer.Error!void {
    var walk: Placeholders = .{ .text = text };
    var copied: usize = 0;
    while (walk.next()) |hole| {
        const value = for (values) |value| {
            if (std.mem.eql(u8, value.name, hole.name)) break value.text;
        } else continue;
        try w.writeAll(text[copied..hole.start]);
        try w.writeAll(value);
        copied = hole.end;
    }
    try w.writeAll(text[copied..]);
}

pub fn render_alloc(
    arena: Allocator,
    text: []const u8,
    values: []const Value,
) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    render(&out.writer, text, values) catch return error.OutOfMemory;
    return out.written();
}

test "prompts texts: content-hashed #ref tags sync across head, tool, fold, overrides" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const orig_edit = embedded(.system, .ref_edit);
    try testing.expect(std.mem.startsWith(u8, orig_edit, "#ref:edit:"));
    try testing.expectEqual(@as(usize, "#ref:edit:".len + 4), orig_edit.len);
    try testing.expect(std.mem.find(u8, embedded(.system, .head_edit), orig_edit) != null);
    try testing.expect(std.mem.find(u8, embedded(.codemode, .core_edit), orig_edit) != null);
    try testing.expect(std.mem.find(u8, embedded(.system, .summary_note), orig_edit) != null);
    // The flow anchor sits in both heads and in the fold note, so a read-only role cites it too.
    const flow = embedded(.system, .ref_flow);
    try testing.expect(std.mem.startsWith(u8, flow, "#ref:flow:"));
    try testing.expect(std.mem.find(u8, embedded(.system, .head_edit), flow) != null);
    try testing.expect(std.mem.find(u8, embedded(.system, .head_read), flow) != null);
    try testing.expect(std.mem.find(u8, embedded(.system, .head_read), orig_edit) == null);
    try testing.expect(std.mem.find(u8, embedded(.system, .summary_note), flow) != null);

    defer reset();
    try install(arena, &.{.{
        .id = id_of(.system, .ref_edit_body),
        .text = "custom edit anchor body for hash tracking",
    }});
    const updated_edit = get(.system, .ref_edit);
    try testing.expect(std.mem.startsWith(u8, updated_edit, "#ref:edit:"));
    try testing.expect(!std.mem.eql(u8, orig_edit, updated_edit));
    try testing.expect(std.mem.find(u8, get(.system, .head_edit), updated_edit) != null);
    try testing.expect(std.mem.find(u8, get(.codemode, .core_edit), updated_edit) != null);
    try testing.expect(std.mem.find(u8, get(.system, .summary_note), updated_edit) != null);
}
