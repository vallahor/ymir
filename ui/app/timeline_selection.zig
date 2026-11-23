//! A pixel selection in visible user-message runs. A view owns one session's runs.
const Selection = @This();
const std = @import("std");
const ymui = @import("ymui");
const model = @import("ymir_client").timeline;
const view_file = @import("timeline_view.zig");
const Context = ymui.Context;
const Point = ymui.event.Point;
const Error = ymui.context.Error;
const RUNS_MAX = 256;

const Position = struct {
    row: model.RowIndex,
    // A row index and its model generation identify the row even after a snapshot reload.
    revision: u32,
    byte: u32,

    fn valid(p: Position, timeline: *const model.Timeline) bool {
        const i = @backingInt(p.row);
        if (i >= timeline.row_count() or timeline.row_revision(i) != p.revision) return false;
        const row = timeline.row(i);
        return row.kind == .user_message and p.byte <= row.body.len;
    }

    fn before(a: Position, b: Position) bool {
        if (a.row == b.row) return a.byte < b.byte;
        return @backingInt(a.row) < @backingInt(b.row);
    }
};

// The existing bubble line boxes, not a second layout or a copy of the model text.
boxes: [RUNS_MAX]ymui.Id = undefined,
starts: [RUNS_MAX]Position = undefined,
ends: [RUNS_MAX]u32 = undefined,
count: u32 = 0,
layout: ?u64 = null,
capture: ymui.Id = .none,
anchor: ?Position = null,
end: ?Position = null,

/// A session switch invalidates the geometry and both ends. Only the id to release survives.
pub fn reset(s: *Selection) void {
    s.* = .{ .capture = s.capture };
}

pub fn begin(s: *Selection, ctx: *const Context) void {
    s.count = 0;
    s.layout = ctx.frame_index + 1;
}

pub fn run(s: *Selection, box: ymui.Id, row: u32, revision: u32, start: u32, end: u32) void {
    std.debug.assert(start <= end);
    if (s.count == RUNS_MAX or end == start or end - start > view_file.LINE_BYTES_MAX) return;
    s.boxes[s.count] = box;
    s.starts[s.count] = .{ .row = .of(row), .revision = revision, .byte = start };
    s.ends[s.count] = end;
    s.count += 1;
}

const Hit = struct { box: ymui.Id, position: Position };

fn hit(s: *const Selection, ctx: *Context, timeline: *const model.Timeline, p: Point) ?Hit {
    if (s.layout != ctx.frame_index) return null;
    for (s.boxes[0..s.count], s.starts[0..s.count], s.ends[0..s.count]) |box, start, end| {
        const target = ctx.target_of(box) orelse continue;
        if (ctx.match_point(p, target) != .yes or !start.valid(timeline)) continue;
        const bytes = timeline.row(@backingInt(start.row)).body[start.byte..end];
        const x = p.x - target.box.x;
        var at: u32 = 0;
        var left: f32 = 0;
        while (at < bytes.len) {
            const after = at + ymui.text_wrap.cut_start(ctx.measure.?, .ui, bytes[at..], 1e-9);
            const right = ctx.text_advance(.ui, bytes[0..after]);
            if (x < (left + right) / 2) break;
            at = after;
            left = right;
        }
        var position = start;
        position.byte += at;
        return .{ .box = box, .position = position };
    }
    return null;
}

fn clear(s: *Selection, ctx: *Context) void {
    ctx.capture_release(s.capture);
    s.capture = .none;
    s.anchor = null;
    s.end = null;
}

fn copy(s: *const Selection, ctx: *Context, timeline: *const model.Timeline) Error!void {
    const a = s.anchor.?;
    const b = s.end orelse return;
    if (!a.valid(timeline) or !b.valid(timeline)) return;
    const first, const last = if (a.before(b)) .{ a, b } else .{ b, a };
    const head = timeline.row(@backingInt(first.row)).body;
    if (first.row == last.row) {
        const bytes = head[first.byte..last.byte];
        if (bytes.len > view_file.COPY_BYTES_MAX) return error.TextFull;
        return ctx.copy(bytes);
    }
    // This slice joins adjacent user messages only. Never bridge a tool or a hidden row.
    if (@backingInt(last.row) != @backingInt(first.row) + 1) return;
    const tail = timeline.row(@backingInt(last.row)).body[0..last.byte];
    const prefix = head[first.byte..];
    if (prefix.len + tail.len + 2 > view_file.COPY_BYTES_MAX) return error.TextFull;
    if (prefix.len == 0) return ctx.copy(tail);
    if (tail.len == 0) return ctx.copy(prefix);
    const span = try ctx.add_text(prefix);
    _ = try ctx.add_text("\n\n");
    const suffix = try ctx.add_text(tail);
    ctx.extras.clipboard = .{ .start = span.start, .len = suffix.start + suffix.len - span.start };
}

/// Find and the active pane get first refusal. Pointer and key events then run in input order.
pub fn input(
    s: *Selection,
    ctx: *Context,
    timeline: *const model.Timeline,
    list: ymui.Id,
    cursor: *?u32,
    enabled: bool,
) Error!void {
    if (s.anchor == null and s.capture != .none) s.clear(ctx);
    if (!enabled or ctx.metrics.unit != .pixel or list == .none) {
        s.clear(ctx);
        return;
    }
    const lane = ctx.target_of(list) orelse return;
    if (s.capture != .none and ctx.capture != s.capture) s.clear(ctx);
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                if (mouse.action == .press) {
                    s.clear(ctx);
                    if (mouse.clicks != 1 or ctx.match(event, lane) != .yes) continue;
                    const at = s.hit(ctx, timeline, mouse.position) orelse continue;
                    s.anchor = at.position;
                    s.capture = at.box;
                    ctx.capture_set(at.box);
                    cursor.* = @backingInt(at.position.row);
                } else {
                    if (s.capture == .none) continue;
                    s.extend(ctx, timeline, lane, mouse.position);
                    ctx.capture_release(s.capture);
                    s.capture = .none;
                    if (s.end) |end| {
                        if (std.meta.eql(s.anchor.?, end)) s.clear(ctx);
                    }
                }
            },
            .motion => |motion| {
                if (s.capture == .none or motion.button != .left) continue;
                s.extend(ctx, timeline, lane, motion.position);
            },
            .key => |key| {
                if (s.anchor == null) continue;
                const letter_c = key.code == .codepoint and key.codepoint == 'c';
                if (key.code == .escape and key.mods.is_none()) {
                    s.clear(ctx);
                } else if (letter_c and key.mods.is_command()) {
                    try s.copy(ctx, timeline);
                } else continue;
            },
            .focus_lost => {
                s.clear(ctx);
                continue;
            },
            else => continue,
        }
        ctx.handle(event, @src());
        ctx.refresh(@src());
    }
}

fn extend(
    s: *Selection,
    ctx: *Context,
    timeline: *const model.Timeline,
    lane: ymui.context.Target,
    p: Point,
) void {
    s.end = null;
    if (ctx.match_point(p, lane) != .yes) return;
    const at = s.hit(ctx, timeline, p) orelse return;
    s.end = at.position;
}
