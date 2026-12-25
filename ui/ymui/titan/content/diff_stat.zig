//! A change count: `+N` in the add color and `-M` in the remove color, in few letters (1.2k);
//! a zero total does not show. `DiffStat.new(add, del, gap)` is the element, `draw` the same
//! labels for a begin/end screen.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;

const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Element = elements.Element;
const Id = id_file.Id;
const Window = elements.Window;

/// The bytes of a compact count with its sign (`+12.3k`).
pub const COUNT_BYTES_MAX = 24;

/// Non-overlapping added, modified, and deleted line counts. Pairing consecutive added and
/// deleted lines inside a hunk yields `mod` without double-counting them in `add` or `del`.
pub const TriCounts = struct {
    add: u64 = 0,
    mod: u64 = 0,
    del: u64 = 0,

    /// Splits a single raw hunk's `(raw_add, raw_del)` lines into non-overlapping `add`, `mod`,
    /// and `del` counts so modified lines are never double-counted.
    pub fn from_hunk(raw_add: u64, raw_del: u64) TriCounts {
        const paired = @min(raw_add, raw_del);
        return .{
            .add = raw_add - paired,
            .mod = paired,
            .del = raw_del - paired,
        };
    }

    /// Accumulates one contiguous hunk block without double-counting modified lines.
    pub fn accumulate_hunk(counts: *TriCounts, raw_add: u64, raw_del: u64) void {
        const delta = from_hunk(raw_add, raw_del);
        counts.add += delta.add;
        counts.mod += delta.mod;
        counts.del += delta.del;
    }

    pub fn total(counts: TriCounts) u64 {
        return counts.add + counts.mod + counts.del;
    }
};

const Slot = struct { add: u64, mod: u64, del: u64, gap: f32 };

/// Shared `+add ~mod -del` tri-stat component for Diff, Git, and PR headers (green / amber / rose).
pub const TriStat = struct {
    pub const Counts = TriCounts;

    pub fn new(add: u64, mod: u64, del: u64, gap: f32) Element {
        return tri(add, mod, del, gap);
    }

    pub fn from_counts(counts: TriCounts, gap: f32) Element {
        return tri(counts.add, counts.mod, counts.del, gap);
    }

    pub fn draw(ctx: *Context, add: u64, mod: u64, del: u64, gap: f32) Error!void {
        return draw_tri(ctx, add, mod, del, gap);
    }

    pub fn draw_counts(ctx: *Context, counts: TriCounts, gap: f32) Error!void {
        return draw_tri(ctx, counts.add, counts.mod, counts.del, gap);
    }
};

/// The two counts with `gap` (in the frame's unit) between them.
pub fn new(add: u64, del: u64, gap: f32) Element {
    return tri(add, 0, del, gap);
}

/// Three non-overlapping counts (`+add`, `~mod`, `-del`) with `gap` between shown segments.
pub fn tri(add: u64, mod: u64, del: u64, gap: f32) Element {
    assert(gap >= 0);
    const window = elements.active_window();
    const index = window.alloc_slot(Slot, .{
        .add = add,
        .mod = mod,
        .del = del,
        .gap = gap,
    }) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    _ = id;
    const slot = window.get_slot(Slot, window.widget_of(node).data);
    try draw_tri(ctx, slot.add, slot.mod, slot.del, slot.gap);
}

/// The counts as `+add ~mod -del` labels in the open element (omits zero counts).
pub fn draw_tri(ctx: *Context, add: u64, mod: u64, del: u64, gap: f32) Error!void {
    assert(gap >= 0);
    var add_buffer: [COUNT_BYTES_MAX]u8 = undefined;
    var mod_buffer: [COUNT_BYTES_MAX]u8 = undefined;
    var del_buffer: [COUNT_BYTES_MAX]u8 = undefined;
    var shown: u8 = 0;
    if (add > 0) {
        _ = try element.label(ctx, @src(), signed(&add_buffer, '+', add), .{
            .role = .mono,
            .type_style = .stat,
            .color = .success,
            .wrap = .none,
        });
        shown += 1;
    }
    if (mod > 0) {
        if (shown > 0 and gap > 0) {
            _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = gap } });
            element.box_end(ctx);
        }
        _ = try element.label(ctx, @src(), signed(&mod_buffer, '~', mod), .{
            .role = .mono,
            .type_style = .stat,
            .color = .warning,
            .wrap = .none,
        });
        shown += 1;
    }
    if (del > 0) {
        if (shown > 0 and gap > 0) {
            _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = gap } });
            element.box_end(ctx);
        }
        _ = try element.label(ctx, @src(), signed(&del_buffer, '-', del), .{
            .role = .mono,
            .type_style = .stat,
            .color = .danger,
            .wrap = .none,
        });
    }
}

/// `sign` and the compact count of `n`.
pub fn signed(buffer: *[COUNT_BYTES_MAX]u8, sign: u8, n: u64) []const u8 {
    buffer[0] = sign;
    const rest = compact_count(buffer[1..], n);
    return buffer[0 .. 1 + rest.len];
}

/// A count in few letters: 999, 1.2k, 12k, 3.4m, 5b. Under 10 of a unit it keeps one decimal
/// (without a `.0`); from 10 it rounds to a whole number.
pub fn compact_count(buffer: []u8, n: u64) []const u8 {
    assert(buffer.len >= COUNT_BYTES_MAX - 1);
    if (n < 1000) return std.mem.print(buffer, "{d}", .{n}) catch unreachable;
    const units = [_]u8{ 'k', 'm', 'b' };
    var value: f64 = @floatFromInt(n);
    for (units) |unit| {
        value /= 1000;
        if (value < 1000 or unit == 'b') {
            if (value < 10) {
                const tenths: u64 = @intFromFloat(@round(value * 10));
                const whole = tenths / 10;
                const part = tenths % 10;
                if (part == 0) return std.mem.print(buffer, "{d}{c}", .{ whole, unit }) catch
                    unreachable;
                const args = .{ whole, part, unit };
                return std.mem.print(buffer, "{d}.{d}{c}", args) catch unreachable;
            }
            const whole: u64 = @intFromFloat(value + 0.5);
            return std.mem.print(buffer, "{d}{c}", .{ whole, unit }) catch unreachable;
        }
    }
    unreachable;
}
