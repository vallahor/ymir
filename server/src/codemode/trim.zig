//! Fits a result into a byte budget without cutting inside a JSON value. A JSON array keeps
//! the longest prefix of whole items that fits, an object the longest prefix of whole fields,
//! a string or plain text the longest prefix cut at a character. The cut result is one valid
//! JSON object: the envelope fields, then `value`, the part kept.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// What the cut value was.
pub const TruncatedKind = enum { array, object, string, text };

/// The fields of a cut result. For an array the items are its elements, for an object its
/// fields, for a string or a text its bytes.
pub const TruncatedEnvelope = struct {
    truncated: bool = true,
    kind: TruncatedKind,
    /// The bytes of `value`, the part kept.
    returned_bytes: usize,
    /// The bytes of the input.
    total_bytes: usize,
    returned_items: usize,
    total_items: usize,
    /// How to get the rest in fewer turns.
    note: []const u8,
};

pub const Cut = struct {
    envelope: TruncatedEnvelope,
    /// The envelope and the kept value as one JSON object.
    json: []const u8,
};

pub const Trimmed = union(enum) {
    /// The input fits: the input itself, or its compact JSON form when only that fits.
    whole: []const u8,
    cut: Cut,
};

/// The parts the binary search counts: whole items of an array or an object, or the bytes of
/// a text.
const Parts = union(enum) {
    /// The JSON text of each element or of each `"key":value` field.
    items: struct { kind: TruncatedKind, texts: []const []const u8 },
    /// Valid UTF-8 text, cut at a character.
    bytes: struct { kind: TruncatedKind, text: []const u8 },

    fn total(parts: Parts) usize {
        return switch (parts) {
            .items => |i| i.texts.len,
            .bytes => |b| b.text.len,
        };
    }

    fn kind(parts: Parts) TruncatedKind {
        return switch (parts) {
            inline else => |p| p.kind,
        };
    }
};

/// `input` within `max_bytes`. `spill_path` ("" for none) names the file with the whole
/// input; the note points to it.
pub fn fit(
    arena: Allocator,
    input: []const u8,
    max_bytes: usize,
    spill_path: []const u8,
) Allocator.Error!Trimmed {
    if (input.len <= max_bytes) return .{ .whole = input };
    const parsed = try parse(arena, input);
    if (parsed) |v| {
        const compact = try std.json.Stringify.valueAlloc(arena, v, .{});
        if (compact.len <= max_bytes) return .{ .whole = compact };
    }
    const parts = try parts_of(arena, input, parsed);
    return .{ .cut = try search(arena, parts, input.len, max_bytes, spill_path) };
}

/// The same as `fit` for a JSON array, object or string only; null: the input is no such JSON
/// value, and the caller cuts it as text its own way.
pub fn fit_json(
    arena: Allocator,
    input: []const u8,
    max_bytes: usize,
    spill_path: []const u8,
) Allocator.Error!?Trimmed {
    const parsed = try parse(arena, input) orelse return null;
    switch (parsed) {
        .array, .object, .string => {},
        else => return null,
    }
    return try fit(arena, input, max_bytes, spill_path);
}

fn parse(arena: Allocator, input: []const u8) Allocator.Error!?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn parts_of(arena: Allocator, input: []const u8, parsed: ?std.json.Value) Allocator.Error!Parts {
    const v = parsed orelse return .{
        .bytes = .{ .kind = .text, .text = try valid_utf8(arena, input) },
    };
    switch (v) {
        .array => |list| {
            const texts = try arena.alloc([]const u8, list.items.len);
            for (list.items, texts) |item, *t| {
                t.* = try std.json.Stringify.valueAlloc(arena, item, .{});
            }
            return .{ .items = .{ .kind = .array, .texts = texts } };
        },
        .object => |map| {
            const texts = try arena.alloc([]const u8, map.count());
            var it = map.iterator();
            var i: usize = 0;
            while (it.next()) |entry| : (i += 1) {
                texts[i] = try std.fmt.allocPrint(arena, "{f}:{s}", .{
                    std.json.fmt(entry.key_ptr.*, .{}),
                    try std.json.Stringify.valueAlloc(arena, entry.value_ptr.*, .{}),
                });
            }
            assert(i == texts.len);
            return .{ .items = .{ .kind = .object, .texts = texts } };
        },
        .string => |s| return .{ .bytes = .{ .kind = .string, .text = s } },
        // A number, a boolean or null that does not fit: its JSON text, as text.
        else => return .{ .bytes = .{ .kind = .text, .text = try valid_utf8(arena, input) } },
    }
}

/// The largest kept part whose envelope fits, by binary search: the envelope grows with the
/// part kept. Even 0 items may not fit a tiny budget; then the envelope keeps 0.
fn search(
    arena: Allocator,
    parts: Parts,
    total_bytes: usize,
    max_bytes: usize,
    spill_path: []const u8,
) Allocator.Error!Cut {
    var lo: usize = 0;
    var hi: usize = parts.total();
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        const cut = try render(arena, parts, mid, total_bytes, spill_path);
        if (cut.json.len <= max_bytes) lo = mid else hi = mid - 1;
    }
    return render(arena, parts, lo, total_bytes, spill_path);
}

/// The envelope with the first `n` parts: items, or bytes cut down to a character.
fn render(
    arena: Allocator,
    parts: Parts,
    n: usize,
    total_bytes: usize,
    spill_path: []const u8,
) Allocator.Error!Cut {
    var kept: std.ArrayList(u8) = .empty;
    var returned_items = n;
    switch (parts) {
        .items => |i| {
            const array = i.kind == .array;
            const open: u8, const close: u8 = if (array) .{ '[', ']' } else .{ '{', '}' };
            try kept.append(arena, open);
            for (i.texts[0..n], 0..) |t, at| {
                if (at > 0) try kept.append(arena, ',');
                try kept.appendSlice(arena, t);
            }
            try kept.append(arena, close);
        },
        .bytes => |b| {
            const end = char_floor(b.text, n);
            returned_items = end;
            try kept.print(arena, "{f}", .{std.json.fmt(b.text[0..end], .{})});
        },
    }
    const envelope: TruncatedEnvelope = .{
        .kind = parts.kind(),
        .returned_bytes = kept.items.len,
        .total_bytes = total_bytes,
        .returned_items = returned_items,
        .total_items = parts.total(),
        .note = try note(arena, parts.kind(), returned_items, parts.total(), spill_path),
    };
    var out: std.ArrayList(u8) = .empty;
    try out.print(
        arena,
        "{{\"truncated\":true,\"kind\":\"{s}\",\"returned_bytes\":{d},\"total_bytes\":{d}," ++
            "\"returned_items\":{d},\"total_items\":{d},\"note\":{f},\"value\":{s}}}",
        .{
            @tagName(envelope.kind),
            envelope.returned_bytes,
            envelope.total_bytes,
            envelope.returned_items,
            envelope.total_items,
            std.json.fmt(envelope.note, .{}),
            kept.items,
        },
    );
    return .{ .envelope = envelope, .json = out.items };
}

/// The actionable note of a cut: project or slice in Lua, or read the whole input.
pub fn note(
    arena: Allocator,
    kind: TruncatedKind,
    returned: usize,
    total: usize,
    spill_path: []const u8,
) Allocator.Error![]const u8 {
    const head = switch (kind) {
        .array => try std.fmt.allocPrint(
            arena,
            "kept the first {d} of {d} items whole. Next step: project in Lua before you " ++
                "return, e.g. pick(r, {{\"path\", \"line\"}}), or return a slice such as " ++
                "items {d} to {d}",
            .{ returned, total, returned + 1, total },
        ),
        .object => try std.fmt.allocPrint(
            arena,
            "kept the first {d} of {d} fields whole. Next step: return only the fields you " ++
                "need, e.g. {{name = r.name}} or pick(r, {{\"field\"}})",
            .{ returned, total },
        ),
        .string, .text => try std.fmt.allocPrint(
            arena,
            "kept the first {d} of {d} bytes, cut at a character. Next step: filter in Lua " ++
                "(for line in s:gmatch(\"[^\\n]+\") do ... end) or return a range " ++
                "s:sub({d}, {d})",
            .{ returned, total, returned + 1, total },
        ),
    };
    if (spill_path.len == 0) return head;
    return std.fmt.allocPrint(
        arena,
        "{s}; the whole output: tools.read{{path=\"{s}\"}}",
        .{ head, spill_path },
    );
}

/// The largest length at most `n` that ends at a character of the valid UTF-8 `text`.
fn char_floor(text: []const u8, n: usize) usize {
    var end = @min(n, text.len);
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

/// `text` with each byte that is not part of valid UTF-8 replaced by U+FFFD.
fn valid_utf8(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (len > 0 and i + len <= text.len and std.unicode.utf8ValidateSlice(text[i .. i + len])) {
            try out.appendSlice(arena, text[i .. i + len]);
            i += len;
        } else {
            try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
        }
    }
    return out.items;
}
