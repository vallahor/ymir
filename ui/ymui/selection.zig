//! Shared browser-like text selection hit-testing, drag threshold, word/paragraph bounds, and
//! edge-scroll math used across timeline, diff, file source, and Markdown preview views.
const std = @import("std");
const event = @import("event.zig");
const metrics = @import("metrics.zig");

pub const Point = event.Point;
pub const Rect = metrics.Rect;

/// Logical pixel distance below which pointer motion after press stays a click.
pub const DRAG_THRESHOLD_PX: f32 = 3.0;

/// Near-tie vertical tolerance (logical px) in gaps between adjacent lines so a press directly
/// over a glyph on the midline picks that glyph instead of an earlier shorter line.
const GAP_TIE_PX: f32 = 1.0;

/// Multi-click window when the platform or test sends `clicks == 1` on rapid clicks.
pub const MULTI_CLICK_MS: u64 = 450;
pub const MULTI_CLICK_SLOP_PX: f32 = 6.0;

pub const DragMode = enum(u8) { char, word, para };

pub const Hit = struct {
    index: u32,
    local_x: f32,
};

/// Single-pass, zero-allocation nearest-run hit tester.
/// Maps points anywhere in the pane:
/// - Above the first visible run -> start of the first visible run (reading order).
/// - Below the last visible run -> end of the last visible run (reading order).
/// - Vertically inside a run's band (`dy == 0`) -> nearest run horizontally on that line.
/// - Strictly in a vertical gap between lines/paragraphs -> nearest line by `y`, breaking
///   sub-pixel midline ties (`<= GAP_TIE_PX`) by smallest `dx`.
pub const HitMatcher = struct {
    point: Point,
    any: bool = false,
    min_y: f32 = std.math.inf(f32),
    max_y: f32 = -std.math.inf(f32),
    first_index: u32 = 0,
    first_y: f32 = std.math.inf(f32),
    first_bottom: f32 = std.math.inf(f32),
    first_x: f32 = std.math.inf(f32),
    first_local_x: f32 = 0,
    last_index: u32 = 0,
    last_y: f32 = -std.math.inf(f32),
    last_bottom: f32 = -std.math.inf(f32),
    last_right: f32 = -std.math.inf(f32),
    last_local_x: f32 = 0,
    best_on_line: bool = false,
    best_index: u32 = 0,
    best_dy: f32 = std.math.inf(f32),
    best_dx: f32 = std.math.inf(f32),
    best_local_x: f32 = 0,

    pub fn init(point: Point) HitMatcher {
        return .{ .point = point };
    }

    pub fn consider(m: *HitMatcher, index: u32, op: Rect, clip: Rect) void {
        const vis = intersect(op, clip);
        if (vis.width <= 0 or vis.height <= 0) return;
        m.consider_band(index, op, vis, vis.y, vis.y + vis.height);
    }

    pub fn consider_band(
        m: *HitMatcher,
        index: u32,
        op: Rect,
        vis: Rect,
        band_top: f32,
        band_bottom: f32,
    ) void {
        if (vis.width <= 0 or vis.height <= 0) return;
        const vis_bottom = vis.y + vis.height;
        const vis_right = vis.x + vis.width;

        if (!m.any) {
            m.any = true;
            m.min_y = band_top;
            m.max_y = band_bottom;
            m.first_index = index;
            m.first_y = vis.y;
            m.first_bottom = vis_bottom;
            m.first_x = vis.x;
            m.first_local_x = vis.x - op.x;
            m.last_index = index;
            m.last_y = vis.y;
            m.last_bottom = vis_bottom;
            m.last_right = vis_right;
            m.last_local_x = vis_right - op.x;
        } else {
            m.min_y = @min(m.min_y, band_top);
            m.max_y = @max(m.max_y, band_bottom);
            const strictly_above = vis_bottom <= m.first_y;
            const same_top_line = vis.y < m.first_bottom and vis_bottom > m.first_y;
            if (strictly_above or (same_top_line and vis.x < m.first_x)) {
                m.first_index = index;
                m.first_y = vis.y;
                m.first_bottom = vis_bottom;
                m.first_x = vis.x;
                m.first_local_x = vis.x - op.x;
            }
            const strictly_below = vis.y >= m.last_bottom;
            const same_bot_line = vis.y < m.last_bottom and vis_bottom > m.last_y;
            if (strictly_below or (same_bot_line and vis_right > m.last_right)) {
                m.last_index = index;
                m.last_y = vis.y;
                m.last_bottom = vis_bottom;
                m.last_right = vis_right;
                m.last_local_x = vis_right - op.x;
            }
        }

        const dy = axis_distance(m.point.y, band_top, band_bottom);
        const dx = axis_distance(m.point.x, vis.x, vis_right);
        const clamped_x = std.math.clamp(m.point.x, vis.x, vis_right);
        const local_x = clamped_x - op.x;

        if (dy == 0) {
            if (!m.best_on_line or dx < m.best_dx) {
                m.best_on_line = true;
                m.best_index = index;
                m.best_dy = 0;
                m.best_dx = dx;
                m.best_local_x = local_x;
            }
            return;
        }
        if (m.best_on_line) return;

        const better = if (dy + GAP_TIE_PX < m.best_dy)
            true
        else if (m.best_dy + GAP_TIE_PX < dy)
            false
        else if (dx != m.best_dx)
            dx < m.best_dx
        else
            dy < m.best_dy;

        if (better) {
            m.best_index = index;
            m.best_dy = dy;
            m.best_dx = dx;
            m.best_local_x = local_x;
        }
    }

    pub fn is_above_first(m: *const HitMatcher) bool {
        if (!m.any) return false;
        const top_pad = @min((m.first_bottom - m.first_y) * 0.5, 8.0);
        return m.point.y < m.min_y - top_pad;
    }

    pub fn is_below_last(m: *const HitMatcher) bool {
        if (!m.any) return false;
        const bot_pad = @min((m.last_bottom - m.last_y) * 0.5, 8.0);
        return m.point.y > m.max_y + bot_pad;
    }

    pub fn finish(m: *const HitMatcher) ?Hit {
        if (!m.any) return null;
        if (m.is_above_first()) {
            return .{ .index = m.first_index, .local_x = m.first_local_x };
        }
        if (m.is_below_last()) {
            return .{ .index = m.last_index, .local_x = m.last_local_x };
        }
        return .{ .index = m.best_index, .local_x = m.best_local_x };
    }
};

pub fn intersect(a: Rect, b: Rect) Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.width, b.x + b.width);
    const y1 = @min(a.y + a.height, b.y + b.height);
    return .{
        .x = x0,
        .y = y0,
        .width = @max(x1 - x0, 0),
        .height = @max(y1 - y0, 0),
    };
}

fn axis_distance(value: f32, lo: f32, hi: f32) f32 {
    if (value < lo) return lo - value;
    if (value > hi) return value - hi;
    return 0;
}

/// True once the pointer moved at least `DRAG_THRESHOLD_PX` logical pixels from `press`.
pub fn past_drag_threshold(press: Point, now: Point) bool {
    const dx = now.x - press.x;
    const dy = now.y - press.y;
    return dx * dx + dy * dy >= DRAG_THRESHOLD_PX * DRAG_THRESHOLD_PX;
}

/// Signed distance past the vertical viewport `[top, bottom]`: negative above, positive below,
/// zero inside.
pub fn edge_delta(y: f32, top: f32, bottom: f32) f32 {
    if (y < top) return y - top;
    if (y > bottom) return y - bottom;
    return 0;
}

/// Tracks rapid consecutive clicks when the event stream reports `clicks == 1`.
pub const ClickTracker = struct {
    clicks: u8 = 0,
    last_ms: u64 = 0,
    last_pos: Point = .{ .x = 0, .y = 0 },

    pub fn resolve(t: *ClickTracker, reported_clicks: u8, now_ms: u64, pos: Point) u8 {
        const clicks: u8 = if (reported_clicks >= 2)
            @min(reported_clicks, 3)
        else blk: {
            const near = @abs(pos.x - t.last_pos.x) <= MULTI_CLICK_SLOP_PX and
                @abs(pos.y - t.last_pos.y) <= MULTI_CLICK_SLOP_PX;
            break :blk if (t.clicks > 0 and now_ms > 0 and t.last_ms > 0 and near and
                now_ms -| t.last_ms <= MULTI_CLICK_MS)
                @min(t.clicks + 1, 3)
            else
                1;
        };
        t.clicks = clicks;
        t.last_ms = now_ms;
        t.last_pos = pos;
        return clicks;
    }

    pub fn reset(t: *ClickTracker) void {
        t.clicks = 0;
    }
};

const WordClass = enum(u8) { word, space, symbol };

fn word_class(byte: u8) WordClass {
    if (std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80) return .word;
    if (byte == ' ' or byte == '\t') return .space;
    return .symbol;
}

/// Byte bounds `[lo, hi)` of the word/run at `pos`, bounded by newlines.
/// Pressing at the end of a line or on a newline steps left to the preceding token on that line.
pub fn word_bounds(bytes: []const u8, pos: u32) [2]u32 {
    if (bytes.len == 0) return .{ 0, 0 };
    const len: u32 = @intCast(bytes.len);
    var idx = @min(pos, len - 1);
    if (pos == len and bytes[idx] == '\n' and idx > 0 and bytes[idx - 1] != '\n') {
        idx -= 1;
    } else if (bytes[idx] == '\n' and idx > 0 and bytes[idx - 1] != '\n') {
        idx -= 1;
    }
    if (bytes[idx] == '\n') return .{ idx, idx };
    const want = word_class(bytes[idx]);
    var lo = idx;
    while (lo > 0 and bytes[lo - 1] != '\n' and word_class(bytes[lo - 1]) == want) {
        lo -= 1;
    }
    var hi = idx + 1;
    while (hi < len and bytes[hi] != '\n' and word_class(bytes[hi]) == want) {
        hi += 1;
    }
    return .{ lo, hi };
}

/// Byte bounds `[lo, hi)` of the paragraph/line containing `pos`, bounded by newlines.
pub fn para_bounds(bytes: []const u8, pos: u32) [2]u32 {
    if (bytes.len == 0) return .{ 0, 0 };
    const len: u32 = @intCast(bytes.len);
    var idx = @min(pos, len - 1);
    if (bytes[idx] == '\n' and idx > 0 and bytes[idx - 1] != '\n') idx -= 1;
    var lo = idx;
    while (lo > 0 and bytes[lo - 1] != '\n') lo -= 1;
    var hi = idx;
    while (hi < len and bytes[hi] != '\n') hi += 1;
    return .{ lo, hi };
}

/// Extends an initial double/triple-clicked unit `[anchor_lo, anchor_hi)` to cover
/// `[hit_lo, hit_hi)`, returning `.{ new_anchor, new_end }`.
pub fn extend_unit_bytes(anchor_lo: u32, anchor_hi: u32, hit_lo: u32, hit_hi: u32) [2]u32 {
    if (hit_lo < anchor_lo) return .{ anchor_hi, hit_lo };
    return .{ anchor_lo, @max(hit_hi, anchor_hi) };
}

test "selection: HitMatcher maps padding, past line end, gaps, above first, and below last" {
    const t = std.testing;
    const clip: Rect = .{ .x = 0, .y = 0, .width = 800, .height = 400 };
    const line1: Rect = .{ .x = 100, .y = 40, .width = 50, .height = 20 };
    const line2: Rect = .{ .x = 100, .y = 80, .width = 300, .height = 20 };

    // Left padding on line 1 -> start of line 1.
    {
        var m = HitMatcher.init(.{ .x = 10, .y = 50 });
        m.consider(0, line1, clip);
        m.consider(1, line2, clip);
        const h = m.finish().?;
        try t.expectEqual(@as(u32, 0), h.index);
        try t.expectEqual(@as(f32, 0), h.local_x);
    }
    // Past line 1 end, directly over x of much longer line 2 -> stays on line 1 end.
    {
        var m = HitMatcher.init(.{ .x = 300, .y = 50 });
        m.consider(0, line1, clip);
        m.consider(1, line2, clip);
        const h = m.finish().?;
        try t.expectEqual(@as(u32, 0), h.index);
        try t.expectEqual(@as(f32, 50), h.local_x);
    }
    // Gap between line 1 (bottom 60) and line 2 (top 80), closer to line 1 (y=64) -> line 1.
    {
        var m = HitMatcher.init(.{ .x = 300, .y = 64 });
        m.consider(0, line1, clip);
        m.consider(1, line2, clip);
        const h = m.finish().?;
        try t.expectEqual(@as(u32, 0), h.index);
        try t.expectEqual(@as(f32, 50), h.local_x);
    }
    // Gap closer to line 2 (y=76) -> line 2 at x=300 (local_x = 200).
    {
        var m = HitMatcher.init(.{ .x = 300, .y = 76 });
        m.consider(0, line1, clip);
        m.consider(1, line2, clip);
        const h = m.finish().?;
        try t.expectEqual(@as(u32, 1), h.index);
        try t.expectEqual(@as(f32, 200), h.local_x);
    }
    // Above first block (y=10) at any x -> start of first block (local_x = 0).
    {
        var m = HitMatcher.init(.{ .x = 300, .y = 10 });
        m.consider(0, line1, clip);
        m.consider(1, line2, clip);
        const h = m.finish().?;
        try t.expectEqual(@as(u32, 0), h.index);
        try t.expectEqual(@as(f32, 0), h.local_x);
    }
    // Below last block (y=200) at any x -> end of last block (local_x = 300).
    {
        var m = HitMatcher.init(.{ .x = 10, .y = 200 });
        m.consider(0, line1, clip);
        m.consider(1, line2, clip);
        const h = m.finish().?;
        try t.expectEqual(@as(u32, 1), h.index);
        try t.expectEqual(@as(f32, 300), h.local_x);
    }
}

test "selection: drag threshold, word/para bounds, and unit extension" {
    const t = std.testing;
    try t.expect(!past_drag_threshold(.{ .x = 10, .y = 10 }, .{ .x = 12, .y = 11 }));
    try t.expect(past_drag_threshold(.{ .x = 10, .y = 10 }, .{ .x = 13, .y = 10 }));

    const s = "Alpha beta gamma.\nSecond line";
    const w = word_bounds(s, 7);
    try t.expectEqualStrings("beta", s[w[0]..w[1]]);
    const w_end = word_bounds(s, @intCast("Alpha beta gamma.".len));
    try t.expectEqualStrings(".", s[w_end[0]..w_end[1]]);
    const p = para_bounds(s, 7);
    try t.expectEqualStrings("Alpha beta gamma.", s[p[0]..p[1]]);

    const fwd = extend_unit_bytes(6, 10, 11, 16);
    try t.expectEqual([2]u32{ 6, 16 }, fwd);
    const bwd = extend_unit_bytes(6, 10, 0, 5);
    try t.expectEqual([2]u32{ 10, 0 }, bwd);
}
