//! Fits a result into a byte budget without cutting inside a JSON value. A JSON array keeps
//! the longest prefix of whole items that fits, an object the longest prefix of whole fields,
//! a string or plain text the longest prefix cut at a character. The cut result is one valid
//! JSON object: the envelope fields, then `value`, the part kept. A JSON input nested deeper
//! than DEPTH_MAX is cut as text: its values are never parsed or written again.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
pub const context_budget = @import("context_budget.zig");
pub const ContextBudget = context_budget.ContextBudget;
pub const PayloadKind = context_budget.PayloadKind;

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

/// The deepest JSON nesting that is parsed; a deeper input is text. Writing a JSON value
/// recurses once per level.
pub const DEPTH_MAX = 64;

/// The size a result may have.
pub const Budget = struct {
    bytes: usize,
    /// The lines (a line feed starts the next); compact JSON is one line.
    lines: usize = std.math.maxInt(usize),
};

/// Returns the context-window-scaled inline budget for `kind` (`.raw` is tighter than `.code`).
/// A scoped `.dynamic_headroom` policy (`WindowGuard.enter_with_budget`) takes the active budget.
pub fn budget_for_window(context_window: u64, kind: PayloadKind) Budget {
    switch (context_budget.active_policy()) {
        .tier => {},
        .dynamic_headroom => if (context_budget.active()) |active| {
            return .{ .bytes = active.inline_bytes(kind) };
        },
    }
    return .{ .bytes = ContextBudget.for_window(context_window).inline_bytes(kind) };
}

/// Fits `input` to the context-window-scaled budget for `kind`.
/// Structured/JSON payloads keep whole items in a valid envelope; plain text keeps whole lines
/// from the head, and raw shell logs keep whole lines from the head and the tail, with explicit
/// remaining-byte guidance.
pub fn fit_for_window(
    arena: Allocator,
    input: []const u8,
    context_window: u64,
    kind: PayloadKind,
    spill_path: []const u8,
) Allocator.Error!Trimmed {
    const budget = budget_for_window(context_window, kind);
    if (input.len <= budget.bytes and line_count(input) <= budget.lines) return .{ .whole = input };
    if (kind == .code and maybe_json(input)) {
        if (try fit_json(arena, input, budget, spill_path)) |trimmed| return trimmed;
    }
    return fit_plain(arena, input, budget.bytes, kind, spill_path);
}

/// The longest prefix of `text` within `room` bytes that ends at a line break (the break is
/// left out); a prefix cut at a character when no line break is in that room.
pub fn line_prefix(text: []const u8, room: usize) []const u8 {
    const end = char_floor(text, room);
    if (end == text.len) return text;
    const nl = std.mem.findScalarLast(u8, text[0..end], '\n') orelse return text[0..end];
    return text[0..nl];
}

/// Share of the content room that a head and tail cut keeps from the head, in percent.
pub const HEAD_PERCENT: usize = 40;

/// A head and tail cut: `text` is the kept head, the omission marker, and the kept tail.
pub const HeadTail = struct {
    text: []const u8,
    /// The bytes of `text` that come from the input (the head and the tail).
    kept_bytes: usize,
};

/// Keeps about 40% of `room` from the head of `text` and 60% from its tail, both snapped to
/// whole lines when a line break is in reach, joined by an omission marker. The result is at
/// most `room` bytes. Null when `text` fits or `room` cannot hold the marker and some content.
pub fn head_tail(arena: Allocator, text: []const u8, room: usize) Allocator.Error!?HeadTail {
    if (text.len <= room) return null;
    const marker_max: usize = @intCast(std.fmt.count(OMIT_MARKER, .{text.len}));
    if (room <= marker_max * 2) return null;
    const content = room - marker_max;
    const head_room = content * HEAD_PERCENT / 100;
    const tail_room = content - head_room;
    const head = line_prefix(text, head_room);
    var tail_start = text.len - tail_room;
    while (tail_start < text.len and (text[tail_start] & 0xC0) == 0x80) tail_start += 1;
    if (std.mem.findScalarPos(u8, text, tail_start, '\n')) |nl| {
        if (nl + 1 < text.len) tail_start = nl + 1;
    }
    assert(head.len <= tail_start);
    const tail = text[tail_start..];
    const omitted = tail_start - head.len;
    const rendered = try std.fmt.allocPrint(arena, "{s}" ++ OMIT_MARKER ++ "{s}", .{
        head,
        omitted,
        tail,
    });
    assert(rendered.len <= room);
    return .{ .text = rendered, .kept_bytes = head.len + tail.len };
}

const OMIT_MARKER = "\n... [omitted {d} B of raw output] ...\n";

fn plain_notice(
    arena: Allocator,
    label: []const u8,
    kept: usize,
    total: usize,
    spill_path: []const u8,
) Allocator.Error![]const u8 {
    const remaining = total -| kept;
    if (spill_path.len == 0) return std.fmt.allocPrint(
        arena,
        "\n... [{s} truncated: kept {d} of {d} B ({d} B remaining); " ++
            "Next step: filter or project in Lua before emitting, " ++
            "e.g. pick(r, {{\"path\", \"line\"}})]\n",
        .{ label, kept, total, remaining },
    );
    return std.fmt.allocPrint(
        arena,
        "\n... [{s} truncated: kept {d} of {d} B ({d} B remaining); " ++
            "full output saved to {s}; Next step: filter in Lua: " ++
            "read{{path={f}, lines={{1, 80}}}} or " ++
            "filter(read{{path={f}}}, {{match=\"...\"}})]\n",
        .{
            label,
            kept,
            total,
            remaining,
            spill_path,
            std.json.fmt(spill_path, .{}),
            std.json.fmt(spill_path, .{}),
        },
    );
}

fn fit_plain(
    arena: Allocator,
    input: []const u8,
    max_bytes: usize,
    kind: PayloadKind,
    spill_path: []const u8,
) Allocator.Error!Trimmed {
    if (input.len <= max_bytes) return .{ .whole = input };
    const clean = try valid_utf8(arena, input);
    const label = switch (kind) {
        .code => "output",
        .raw => "raw output",
    };
    // The longest notice: kept and remaining each have at most the digits of the input length
    // (the notice with kept 0 has one kept digit).
    const zero_notice = try plain_notice(arena, label, 0, input.len, spill_path);
    const digits_max: usize = @intCast(std.fmt.count("{d}", .{input.len}));
    const room = max_bytes -| (zero_notice.len + digits_max - 1);
    const cut: HeadTail = switch (kind) {
        .code => blk: {
            const prefix = line_prefix(clean, room);
            break :blk .{ .text = prefix, .kept_bytes = prefix.len };
        },
        .raw => try head_tail(arena, clean, room) orelse blk: {
            const prefix = line_prefix(clean, room);
            break :blk .{ .text = prefix, .kept_bytes = prefix.len };
        },
    };
    const notice = try plain_notice(arena, label, cut.kept_bytes, input.len, spill_path);
    const rendered = try std.fmt.allocPrint(arena, "{s}{s}", .{ cut.text, notice });
    return .{ .cut = .{
        .envelope = .{
            .kind = .text,
            .returned_bytes = cut.text.len,
            .total_bytes = input.len,
            .returned_items = cut.kept_bytes,
            .total_items = input.len,
            .note = notice,
        },
        .json = rendered,
    } };
}

pub const Trimmed = union(enum) {
    /// The input fits: the input itself, or its compact JSON form when only that fits.
    whole: []const u8,
    cut: Cut,
};

/// The parts the binary search counts: whole items of an array or an object, or the bytes of
/// a text.
const Parts = union(enum) {
    /// The JSON text of each element or of each `"key":value` field, as far as the budget can
    /// hold them; `total` counts all.
    items: struct { kind: TruncatedKind, texts: []const []const u8, total: usize },
    /// Valid UTF-8 text, cut at a character.
    bytes: struct { kind: TruncatedKind, text: []const u8 },

    fn total(parts: Parts) usize {
        return switch (parts) {
            .items => |i| i.total,
            .bytes => |b| b.text.len,
        };
    }

    /// The most parts that may fit: the binary search's upper end.
    fn most(parts: Parts, max_bytes: usize) usize {
        return switch (parts) {
            .items => |i| i.texts.len,
            .bytes => |b| @min(b.text.len, max_bytes),
        };
    }

    fn kind(parts: Parts) TruncatedKind {
        return switch (parts) {
            inline else => |p| p.kind,
        };
    }
};

/// `input` within `budget`. `spill_path` ("" for none) names the file with the whole input;
/// the note points to it.
pub fn fit(
    arena: Allocator,
    input: []const u8,
    budget: Budget,
    spill_path: []const u8,
) Allocator.Error!Trimmed {
    const parsed = if (depth_within(input)) try parse(arena, input) else null;
    return fit_parsed(arena, input, parsed, budget, spill_path);
}

/// The same as `fit` for a JSON array, object or string only; null: the input is no such JSON
/// value or nests deeper than DEPTH_MAX, and the caller cuts it as text its own way.
pub fn fit_json(
    arena: Allocator,
    input: []const u8,
    budget: Budget,
    spill_path: []const u8,
) Allocator.Error!?Trimmed {
    if (!maybe_json(input)) return null;
    const parsed = try parse(arena, input) orelse return null;
    switch (parsed) {
        .array, .object, .string => {},
        else => return null,
    }
    return try fit_parsed(arena, input, parsed, budget, spill_path);
}

/// The input may be a JSON array, object or string that fit_json takes: its first byte that is
/// no white space opens one, and it nests at most DEPTH_MAX deep. No allocation.
pub fn maybe_json(input: []const u8) bool {
    const start = std.mem.trimStart(u8, input, " \t\r\n");
    if (start.len == 0) return false;
    switch (start[0]) {
        '[', '{', '"' => {},
        else => return false,
    }
    return depth_within(input);
}

/// The brackets of `input` outside its strings nest at most DEPTH_MAX deep.
pub fn depth_within(input: []const u8) bool {
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    for (input) |byte| {
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (byte == '\\') {
                escaped = true;
            } else if (byte == '"') {
                in_string = false;
            }
            continue;
        }
        switch (byte) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > DEPTH_MAX) return false;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return true;
}

fn fit_parsed(
    arena: Allocator,
    input: []const u8,
    parsed: ?std.json.Value,
    budget: Budget,
    spill_path: []const u8,
) Allocator.Error!Trimmed {
    if (input.len <= budget.bytes and line_count(input) <= budget.lines) return .{ .whole = input };
    if (parsed) |v| {
        // Compact JSON is one line.
        const compact = try std.json.Stringify.valueAlloc(arena, v, .{});
        if (compact.len <= budget.bytes) return .{ .whole = compact };
    }
    const parts = try parts_of(arena, input, parsed, budget.bytes);
    return .{ .cut = try search(arena, parts, input.len, budget.bytes, spill_path) };
}

fn line_count(text: []const u8) usize {
    return std.mem.countScalar(u8, text, '\n') + 1;
}

fn parse(arena: Allocator, input: []const u8) Allocator.Error!?std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The parts of `parsed`, or of `input` as text. Items are written only while their sum,
/// with a comma each, stays within `max_bytes`: more can never fit.
fn parts_of(
    arena: Allocator,
    input: []const u8,
    parsed: ?std.json.Value,
    max_bytes: usize,
) Allocator.Error!Parts {
    const v = parsed orelse return .{
        .bytes = .{ .kind = .text, .text = try valid_utf8(arena, input) },
    };
    switch (v) {
        .array => |list| {
            var texts: std.ArrayList([]const u8) = .empty;
            var sum: usize = 0;
            for (list.items) |item| {
                const t = try std.json.Stringify.valueAlloc(arena, item, .{});
                sum += t.len + 1;
                if (sum > max_bytes) break;
                try texts.append(arena, t);
            }
            return .{ .items = .{
                .kind = .array,
                .texts = texts.items,
                .total = list.items.len,
            } };
        },
        .object => |map| {
            var texts: std.ArrayList([]const u8) = .empty;
            var sum: usize = 0;
            var it = map.iterator();
            while (it.next()) |entry| {
                const t = try std.fmt.allocPrint(arena, "{f}:{s}", .{
                    std.json.fmt(entry.key_ptr.*, .{}),
                    try std.json.Stringify.valueAlloc(arena, entry.value_ptr.*, .{}),
                });
                sum += t.len + 1;
                if (sum > max_bytes) break;
                try texts.append(arena, t);
            }
            assert(texts.items.len <= map.count());
            return .{ .items = .{
                .kind = .object,
                .texts = texts.items,
                .total = map.count(),
            } };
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
    var hi: usize = parts.most(max_bytes);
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
        .array => if (returned == 0) try std.fmt.allocPrint(
            arena,
            "kept 0 of {d} items: the first item alone is over the budget. Next step: project " ++
                "in Lua before you return, e.g. pick(r, {{\"path\", \"line\"}}), or return " ++
                "fewer fields of each item",
            .{total},
        ) else try std.fmt.allocPrint(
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
        "{s}; the whole output: read{{path=\"{s}\"}}",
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

comptime {
    _ = context_budget;
}
