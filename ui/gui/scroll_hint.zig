//! Accept integer scrolls in a fully visible, balanced clip. A hint alone is not evidence
//! that any pixel can move: compare the translated primitive streams before copying.
const std = @import("std");
const ymui = @import("ymui");
const paint = @import("paint.zig");
const Rect = paint.PixelRect;

pub const Pixels = struct {
    box: Rect,
    offset_y: i32,
    // One-based clip callback ordinals. Each balanced push/pop calls Recorder.clip once.
    push: usize,
    pop: usize,
};

fn whole(value: f32) bool {
    return @abs(value) < (1 << 24) and @trunc(value) == value;
}

pub fn resolve(frame: *const ymui.Frame, density: f32, view: Rect) ?Pixels {
    const hint = frame.scroll_hint orelse return null;
    const offset = hint.offset_y * density;
    const box = hint.box;
    if (!whole(offset) or !whole(box.x * density) or !whole(box.y * density) or
        !whole((box.x + box.width) * density) or !whole((box.y + box.height) * density))
    {
        return null;
    }
    const region = paint.pixel_rect(box, density);
    if (region.is_empty() or !std.meta.eql(region, region.intersect(view))) return null;
    var clips: [paint.CLIP_DEPTH_MAX]Rect = undefined;
    var depth: usize = 0;
    var ordinal: usize = 0;
    var match_depth: usize = 0;
    var push: usize = 0;
    var pop: usize = 0;
    for (frame.commands) |command| switch (command.kind) {
        .scissor_start => {
            ordinal += 1;
            if (depth == clips.len) return null;
            const parent = if (depth == 0) view else clips[depth - 1];
            clips[depth] = parent.intersect(paint.pixel_rect(command.box, density));
            if (std.meta.eql(command.box, box) and std.meta.eql(clips[depth], region)) {
                if (push != 0) return null;
                push = ordinal;
                match_depth = depth + 1;
            }
            depth += 1;
        },
        .scissor_end => {
            if (depth == 0) return null;
            ordinal += 1;
            if (depth == match_depth and pop == 0) pop = ordinal;
            depth -= 1;
        },
        else => {},
    };
    if (pop == 0 or depth != 0) return null;
    return .{ .box = region, .offset_y = @intFromFloat(offset), .push = push, .pop = pop };
}
