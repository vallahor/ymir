//! Selection over the source bytes of a laid-out TextView. The caller owns this state.

const std = @import("std");
const context = @import("context.zig");
const event = @import("event.zig");
const metrics = @import("metrics.zig");
const Id = @import("id.zig").Id;
const wrap = @import("text_wrap.zig");

pub const FRAGMENTS_MAX = 2048;
pub const Range = struct { start: u32, end: u32 };

anchor: u32 = 0,
caret: u32 = 0,
owner: Id = .none,
press: ?Press = null,
count: u32 = 0,
ids: [FRAGMENTS_MAX]Id = undefined,
links: [FRAGMENTS_MAX]Id = undefined,
ranges: [FRAGMENTS_MAX]Range = undefined,
roles: [FRAGMENTS_MAX]metrics.TextRole = undefined,

const Selection = @This();
const Press = struct { position: metrics.Point, link: Id };
const Hit = struct { index: u32, target: context.Target };

/// Discard the selection and the old geometry when the source changes identity.
pub fn reset(selection: *Selection) void {
    selection.anchor = 0;
    selection.caret = 0;
    selection.count = 0;
    selection.press = null;
}

pub fn range(selection: *const Selection) Range {
    return .{
        .start = @min(selection.anchor, selection.caret),
        .end = @max(selection.anchor, selection.caret),
    };
}

pub const Error = context.Error || error{TextViewLimit};

pub fn record(
    selection: *Selection,
    id: Id,
    link: Id,
    bytes: Range,
    role: metrics.TextRole,
) Error!void {
    if (selection.count == FRAGMENTS_MAX) return error.TextViewLimit;
    const index = selection.count;
    selection.ids[index] = id;
    selection.links[index] = link;
    selection.ranges[index] = bytes;
    selection.roles[index] = role;
    selection.count += 1;
}

/// Read events against the prior layout. Return a link only for an unmodified click.
pub fn read(
    selection: *Selection,
    ctx: *context.Context,
    owner: Id,
    source: []const u8,
    disabled: bool,
    tab_index: u16,
) Error!Id {
    if (selection.owner != owner or !edge(source, selection.anchor) or
        !edge(source, selection.caret))
    {
        if (selection.owner != .none) selection.reset();
        selection.owner = owner;
    }
    defer selection.count = 0;
    if (disabled) {
        ctx.capture_release(owner);
        selection.press = null;
        return .none;
    }
    _ = try ctx.tab_stop(owner, .field, tab_index);
    if (ctx.capture != owner) selection.press = null;
    var link: Id = .none;
    for (ctx.frame_events()) |*input| {
        if (input.handled) continue;
        switch (input.data) {
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                switch (mouse.action) {
                    .press => {
                        if (ctx.capture != .none) continue;
                        const hit = selection.hit_at(ctx, source, mouse.position, true) orelse
                            continue;
                        var focus_target = hit.target;
                        focus_target.id = owner;
                        _ = ctx.take_focus(focus_target);
                        ctx.capture_set(owner);
                        selection.caret = selection.offset(ctx, source, hit, mouse.position.x);
                        if (!mouse.mods.shift) selection.anchor = selection.caret;
                        selection.press = .{
                            .position = mouse.position,
                            .link = if (mouse.mods.is_none()) selection.links[hit.index] else .none,
                        };
                    },
                    .release => {
                        if (ctx.capture != owner) continue;
                        link = selection.release(ctx, source, mouse);
                    },
                }
                ctx.handle(input, @src());
            },
            .motion => |motion| {
                if (ctx.capture != owner) continue;
                selection.drag(ctx, source, motion.position);
                ctx.handle(input, @src());
            },
            .key => |key| {
                if (ctx.focus != owner) continue;
                if (try selection.keypress(ctx, source, key)) ctx.handle(input, @src());
            },
            .focus_lost => {
                selection.press = null;
                ctx.capture_release(owner);
            },
            else => {},
        }
    }
    return link;
}

fn release(
    selection: *Selection,
    ctx: *context.Context,
    source: []const u8,
    mouse: event.Mouse,
) Id {
    defer ctx.capture_release(selection.owner);
    defer selection.press = null;
    const press = selection.press orelse return .none;
    selection.drag(ctx, source, mouse.position);
    if (!same_point(press.position, mouse.position) or !mouse.mods.is_none()) return .none;
    if (selection.press.?.link == .none) return .none;
    const hit = selection.hit_at(ctx, source, mouse.position, true) orelse return .none;
    return if (selection.links[hit.index] == press.link) press.link else .none;
}

fn drag(
    selection: *Selection,
    ctx: *context.Context,
    source: []const u8,
    point: metrics.Point,
) void {
    const press = selection.press orelse return;
    if (!same_point(press.position, point)) selection.press.?.link = .none;
    const hit = selection.hit_at(ctx, source, point, false) orelse return;
    selection.caret = selection.offset(ctx, source, hit, point.x);
}

fn same_point(a: metrics.Point, b: metrics.Point) bool {
    return a.x == b.x and a.y == b.y;
}

fn edge(text: []const u8, at: u32) bool {
    return at <= text.len and (at == text.len or text[at] & 0xc0 != 0x80);
}

fn hit_at(
    selection: *const Selection,
    ctx: *const context.Context,
    source: []const u8,
    point: metrics.Point,
    exact: bool,
) ?Hit {
    var hit: ?Hit = null;
    var vertical = std.math.inf(f32);
    var horizontal = std.math.inf(f32);
    for (0..selection.count) |index| {
        const bytes = selection.ranges[index];
        if (!(edge(source, bytes.start) and edge(source, bytes.end))) continue;
        const target = ctx.target_of(selection.ids[index]) orelse continue;
        const candidate: Hit = .{ .index = @intCast(index), .target = target };
        if (exact) {
            if (ctx.match_point(point, target) == .yes) return candidate;
            continue;
        }
        const box = target.clip orelse target.box;
        if (box.width <= 0 or box.height <= 0) continue;
        const y = distance(point.y, box.y, box.y + box.height);
        const x = distance(point.x, box.x, box.x + box.width);
        if (y > vertical or (y == vertical and x >= horizontal)) continue;
        vertical = y;
        horizontal = x;
        hit = candidate;
    }
    return hit;
}

fn distance(at: f32, start: f32, end: f32) f32 {
    return @max(0, @max(start - at, at - end));
}

fn offset(
    selection: *const Selection,
    ctx: *const context.Context,
    source: []const u8,
    hit: Hit,
    x: f32,
) u32 {
    const bytes = selection.ranges[hit.index];
    const role = selection.roles[hit.index];
    const measure = ctx.measure.?;
    const relative = x - hit.target.box.x;
    if (relative <= 0) return bytes.start;
    if (relative >= hit.target.box.width) return bytes.end;
    return bytes.start + wrap.nearest_edge(measure, role, source[bytes.start..bytes.end], relative);
}

fn keypress(
    selection: *Selection,
    ctx: *context.Context,
    source: []const u8,
    key: event.Key,
) Error!bool {
    const chosen = selection.range();
    if (key.mods.is_command() and key.code == .codepoint and key.codepoint == 'c') {
        if (chosen.start != chosen.end) try ctx.copy(source[chosen.start..chosen.end]);
        return true;
    }
    if (!key.mods.eql(.{ .shift = true })) return false;
    if (selection.count == 0) return false;
    const first = selection.ranges[0].start;
    const stop = @min(selection.ranges[selection.count - 1].end, source.len);
    if (first > stop or selection.caret < first or selection.caret > stop) return false;
    const caret = selection.caret;
    selection.caret = switch (key.code) {
        .left => if (caret > first) previous_edge(source, caret) else caret,
        .right => if (caret < stop) next_edge(source, caret) else caret,
        else => return false,
    };
    selection.press = null;
    ctx.capture_release(selection.owner);
    return true;
}

fn previous_edge(bytes: []const u8, at: u32) u32 {
    var next = at - 1;
    for (0..3) |_| {
        if (edge(bytes, next)) break;
        next -= 1;
    }
    return next;
}

fn next_edge(bytes: []const u8, at: u32) u32 {
    return at + (std.unicode.utf8ByteSequenceLength(bytes[at]) catch unreachable);
}
