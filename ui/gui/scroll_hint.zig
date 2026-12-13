//! Accept up to `MAX_REGIONS` non-overlapping scrolls in fully visible, balanced clips, snapping
//! fractional physical pixel displacements cleanly. A hint alone is not evidence that any pixel
//! can move: compare the translated primitive streams before copying.
const std = @import("std");
const ymui = @import("ymui");
const paint = @import("paint.zig");
const Rect = paint.PixelRect;

pub const MAX_REGIONS = ymui.command.ScrollHints.MAX_REGIONS;

pub const Pixels = struct {
    box: Rect,
    offset_y: i32,
    // One-based frame scissor ordinals. Internal painter clips do not count.
    push: usize,
    pop: usize,
};

pub const Resolved = struct {
    items: [MAX_REGIONS]Pixels = undefined,
    count: u8 = 0,

    pub fn slice(resolved: *const Resolved) []const Pixels {
        return resolved.items[0..resolved.count];
    }
};

fn in_pixel_range(value: f32) bool {
    return std.math.isFinite(value) and @abs(value) < (1 << 24);
}

const Candidate = struct {
    logical: ymui.metrics.Rect,
    region: Rect,
    offset_y: i32,
    match_depth: usize = 0,
    push: usize = 0,
    pop: usize = 0,
    invalid: bool = false,
};

pub fn resolve(frame: *const ymui.Frame, density: f32, view: Rect) Resolved {
    var resolved: Resolved = .{};
    if (!std.math.isFinite(density) or density <= 0) return resolved;
    const raw = frame.scroll_hints.slice();
    if (raw.len == 0) return resolved;

    var candidates: [MAX_REGIONS]Candidate = undefined;
    var candidate_count: usize = 0;
    for (raw) |hint| {
        if (candidate_count == MAX_REGIONS) break;
        const offset = hint.offset_y * density;
        const box = hint.box;
        if (!in_pixel_range(offset)) continue;
        if (!in_pixel_range(box.x * density) or !in_pixel_range(box.y * density) or
            !in_pixel_range((box.x + box.width) * density) or
            !in_pixel_range((box.y + box.height) * density)) continue;
        // The painter snaps the scissor edges, including fractional ends. Track that same pixel
        // box and snap non-integer physical pixel offsets cleanly to the nearest pixel.
        const region = paint.pixel_rect(box, density);
        if (region.is_empty() or !std.meta.eql(region, region.intersect(view))) continue;
        candidates[candidate_count] = .{
            .logical = box,
            .region = region,
            .offset_y = @intFromFloat(@round(offset)),
        };
        candidate_count += 1;
    }
    if (candidate_count == 0) return resolved;

    var clips: [paint.CLIP_DEPTH_MAX]Rect = undefined;
    var depth: usize = 0;
    var ordinal: usize = 0;
    for (frame.commands) |command| switch (command.kind) {
        .scissor_start => {
            ordinal += 1;
            if (depth == clips.len) return resolved;
            const parent = if (depth == 0) view else clips[depth - 1];
            clips[depth] = parent.intersect(paint.pixel_rect(command.box, density));
            for (candidates[0..candidate_count]) |*cand| {
                if (cand.invalid) continue;
                if (std.meta.eql(command.box, cand.logical) and
                    std.meta.eql(clips[depth], cand.region))
                {
                    if (cand.push != 0) {
                        cand.invalid = true;
                    } else {
                        cand.push = ordinal;
                        cand.match_depth = depth + 1;
                    }
                }
            }
            depth += 1;
        },
        .scissor_end => {
            if (depth == 0) return resolved;
            ordinal += 1;
            for (candidates[0..candidate_count]) |*cand| {
                if (!cand.invalid and depth == cand.match_depth and cand.pop == 0) {
                    cand.pop = ordinal;
                }
            }
            depth -= 1;
        },
        else => {},
    };
    if (depth != 0) return resolved;

    for (candidates[0..candidate_count]) |cand| {
        if (cand.invalid or cand.pop == 0) continue;
        var overlaps = false;
        for (resolved.slice()) |existing| {
            if (!cand.region.intersect(existing.box).is_empty()) {
                overlaps = true;
                break;
            }
        }
        if (overlaps) continue;
        resolved.items[resolved.count] = .{
            .box = cand.region,
            .offset_y = cand.offset_y,
            .push = cand.push,
            .pop = cand.pop,
        };
        resolved.count += 1;
    }
    return resolved;
}

test "scroll_hint: resolves up to 4 concurrent non-overlapping regions and snaps fractional offsets" {
    const view: Rect = .{ .x = 0, .y = 0, .width = 1200, .height = 800 };
    const sidebar: ymui.metrics.Rect = .{ .x = 0, .y = 32, .width = 240, .height = 700 };
    const timeline: ymui.metrics.Rect = .{ .x = 240, .y = 32, .width = 500, .height = 700 };
    const diff: ymui.metrics.Rect = .{ .x = 740, .y = 32, .width = 220, .height = 700 };
    const worker: ymui.metrics.Rect = .{ .x = 960, .y = 32, .width = 240, .height = 700 };
    const scissor: ymui.Command.Kind = .{ .scissor_start = .{
        .horizontal = false,
        .vertical = true,
    } };
    const commands = [_]ymui.Command{
        .{ .box = sidebar, .kind = scissor },
        .{ .box = sidebar, .kind = .scissor_end },
        .{ .box = timeline, .kind = scissor },
        .{ .box = timeline, .kind = .scissor_end },
        .{ .box = diff, .kind = scissor },
        .{ .box = diff, .kind = .scissor_end },
        .{ .box = worker, .kind = scissor },
        .{ .box = worker, .kind = .scissor_end },
    };
    var hints: ymui.ScrollHints = .{};
    hints.add(.{ .box = sidebar, .offset_y = 10.4 });
    hints.add(.{ .box = timeline, .offset_y = 42.6 });
    hints.add(.{ .box = diff, .offset_y = -3.6 });
    hints.add(.{ .box = worker, .offset_y = 100.25 });
    const frame: ymui.Frame = .{
        .metrics = .pixels(.{ .width = 1200, .height = 800 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
        .scroll_hints = hints,
    };
    const resolved = resolve(&frame, 1, view);
    try std.testing.expectEqual(@as(u8, 4), resolved.count);
    try std.testing.expectEqual(@as(i32, 10), resolved.items[0].offset_y);
    try std.testing.expectEqual(@as(usize, 1), resolved.items[0].push);
    try std.testing.expectEqual(@as(usize, 2), resolved.items[0].pop);
    try std.testing.expectEqual(@as(i32, 43), resolved.items[1].offset_y);
    try std.testing.expectEqual(@as(usize, 3), resolved.items[1].push);
    try std.testing.expectEqual(@as(usize, 4), resolved.items[1].pop);
    try std.testing.expectEqual(@as(i32, -4), resolved.items[2].offset_y);
    try std.testing.expectEqual(@as(i32, 100), resolved.items[3].offset_y);

    // At 1.5x density, fractional physical offsets still snap cleanly instead of rejecting.
    const view_hi: Rect = .{ .x = 0, .y = 0, .width = 1800, .height = 1200 };
    const hi = resolve(&frame, 1.5, view_hi);
    try std.testing.expectEqual(@as(u8, 4), hi.count);
    try std.testing.expectEqual(@as(i32, 16), hi.items[0].offset_y);
    try std.testing.expectEqual(@as(i32, 64), hi.items[1].offset_y);
}

test "scroll_hint: rejects overlapping regions while keeping earlier valid region" {
    const view: Rect = .{ .x = 0, .y = 0, .width = 600, .height = 400 };
    const a: ymui.metrics.Rect = .{ .x = 0, .y = 0, .width = 300, .height = 400 };
    const b: ymui.metrics.Rect = .{ .x = 200, .y = 0, .width = 300, .height = 400 };
    const scissor: ymui.Command.Kind = .{ .scissor_start = .{
        .horizontal = false,
        .vertical = true,
    } };
    const commands = [_]ymui.Command{
        .{ .box = a, .kind = scissor },
        .{ .box = a, .kind = .scissor_end },
        .{ .box = b, .kind = scissor },
        .{ .box = b, .kind = .scissor_end },
    };
    var hints: ymui.ScrollHints = .{};
    hints.add(.{ .box = a, .offset_y = 12 });
    hints.add(.{ .box = b, .offset_y = 24 });
    const frame: ymui.Frame = .{
        .metrics = .pixels(.{ .width = 600, .height = 400 }, 1),
        .commands = &commands,
        .data = &.{},
        .text = "",
        .scroll_hints = hints,
    };
    const resolved = resolve(&frame, 1, view);
    try std.testing.expectEqual(@as(u8, 1), resolved.count);
    try std.testing.expectEqual(@as(i32, 12), resolved.items[0].offset_y);
}
