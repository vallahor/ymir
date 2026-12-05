//! Pixel selection across visible timeline runs (user bubbles, assistant Markdown, clipped code,
//! and tool output). A view owns one session's runs.
//! reference: src/gui/app_select.odin:32-483
const Selection = @This();
const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const model = ymir_client.timeline;
const wire = ymir_client.wire;
const markdown = @import("markdown.zig");
const view_file = @import("timeline_view.zig");
const Context = ymui.Context;
const Rect = ymui.metrics.Rect;
const Point = ymui.event.Point;
const Error = ymui.context.Error;
const RUNS_MAX = 512;
/// The buttons and chips of one layout that take their own presses. A screen of file chips
/// lists one per chip; a footer, a bar or a Cite button one each.
const SKIPS_MAX = 512;

fn selectable_kind(kind: wire.ItemKind) bool {
    return switch (kind) {
        .user_message, .agent_message, .tool_call, .command => true,
        else => false,
    };
}

pub const Source = enum { body, input, display, executed, output };

/// Borrowed for one call: positions keep offsets, never slices into the display caches.
pub const Sources = struct {
    timeline: *const model.Timeline,
    view: *const view_file.View,
};

pub const Position = struct {
    row: model.RowIndex,
    // A row index and its model generation identify the row even after a snapshot reload.
    revision: u32,
    byte: u32,
    source: Source = .body,

    fn bytes(p: Position, sources: Sources) ?[]const u8 {
        const i = @backingInt(p.row);
        if (i >= sources.timeline.row_count()) return null;
        if (sources.timeline.row_revision(i) != p.revision) return null;
        const row = sources.timeline.row(i);
        if (!selectable_kind(row.kind)) return null;
        switch (p.source) {
            .input, .executed, .display => if (p.source != sources.view.input_source(row)) {
                return null;
            },
            .body, .output => {},
        }
        const text = sources.view.selection_text(row, p.source) orelse return null;
        return if (p.byte <= text.len) text else null;
    }

    pub fn before(a: Position, b: Position) bool {
        if (a.row == b.row) return a.byte < b.byte;
        return @backingInt(a.row) < @backingInt(b.row);
    }
};

pub const Run = struct {
    box: ymui.Id,
    /// Inline segments share their wrapped line's vertical hit band.
    line_box: ymui.Id = .none,
    clip_box: ymui.Id = .none,
    start: Position,
    end: u32,
    role: ymui.metrics.TextRole = .ui,
    clipped_code: bool = false,
    left_inset: f32 = 0,
    scroll_x: f32 = 0,
    view_width: f32 = 0,
    content_width: f32 = 0,
};

// Existing drawn line boxes, not a second layout or a copy of the model text.
runs: [RUNS_MAX]Run = undefined,
count: u32 = 0,
skips: [SKIPS_MAX]ymui.Id = undefined,
skip_count: u16 = 0,
/// The last layout had more targets than `skips` holds: a press can be on a target that is not
/// listed, so a press starts no selection and goes to the elements.
skips_full: bool = false,
layout: ?u64 = null,
capture: ymui.Id = .none,
anchor: ?Position = null,
end: ?Position = null,
/// How far the dragging pointer is past the list's top (negative) or bottom (positive), in
/// the frame's unit; 0: inside, or no drag.
edge: f32 = 0,

/// A session switch invalidates the geometry and both ends. Only the id to release survives.
pub fn reset(s: *Selection) void {
    s.* = .{ .capture = s.capture };
}

pub fn begin(s: *Selection, ctx: *const Context) void {
    s.count = 0;
    s.skip_count = 0;
    s.skips_full = false;
    s.layout = ctx.frame_index + 1;
}

/// Register an interactive target (Cite button, inline file chip, quote chip) whose clicks must
/// not be intercepted or clear selection before the target handles them.
pub fn add_skip(s: *Selection, id: ymui.Id) void {
    if (id == .none) return;
    if (s.skip_count >= s.skips.len) {
        s.skips_full = true;
        return;
    }
    s.skips[s.skip_count] = id;
    s.skip_count += 1;
}

pub fn run(s: *Selection, box: ymui.Id, row: u32, revision: u32, start: u32, end: u32) void {
    s.add_run(.{
        .box = box,
        .start = .{ .row = .of(row), .revision = revision, .byte = start },
        .end = end,
    });
}

pub fn add_run(s: *Selection, r: Run) void {
    std.debug.assert(r.start.byte <= r.end);
    if (s.count == RUNS_MAX or r.end == r.start.byte) return;
    if (r.end - r.start.byte > view_file.LINE_BYTES_MAX) return;
    s.runs[s.count] = r;
    s.count += 1;
}

const Hit = struct { box: ymui.Id, position: Position };

fn byte_at_mono_x(line: []const u8, local_x: f32, cell_width: f32) u32 {
    if (local_x <= 0 or cell_width <= 0) return 0;
    var x: f32 = 0;
    var i: usize = 0;
    while (i < line.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const step = @min(seq_len, line.len - i);
        const adv = if (line[i] == '\t')
            cell_width * @as(f32, @floatFromInt(markdown.TAB_COLUMNS))
        else
            cell_width;
        if (local_x < x + adv / 2) return @intCast(i);
        x += adv;
        i += step;
    }
    return @intCast(line.len);
}

fn rect_of(box: Rect) markdown.Rect {
    return .{ .x = box.x, .y = box.y, .w = box.width, .h = box.height };
}

fn hit(
    s: *const Selection,
    ctx: *Context,
    sources: Sources,
    lane_box: Rect,
    p: Point,
    dragging: bool,
) ?Hit {
    if (s.layout != ctx.frame_index) return null;
    const lane_rect = rect_of(lane_box);
    const mouse_y = if (dragging and lane_rect.h > 0)
        std.math.clamp(p.y, lane_rect.y + 1, lane_rect.y + @max(lane_rect.h - 1, 1))
    else
        p.y;
    var best: ?Hit = null;
    var best_score: f32 = std.math.inf(f32);
    for (s.runs[0..s.count]) |r| {
        const target = ctx.target_of(r.box) orelse continue;
        const body = r.start.bytes(sources) orelse continue;
        const row = sources.timeline.row(@backingInt(r.start.row));
        if (r.end > body.len or r.start.byte > r.end) continue;
        const bytes = body[r.start.byte..r.end];
        const band = if (r.line_box == .none)
            target.box
        else
            ctx.box_of(r.line_box) orelse continue;
        // Rank actual glyph runs, not the extra leading in their line bands.
        const line = if (target.box.height > 0) target.box else band;
        const base_x = target.box.x + r.left_inset;
        const op_r: markdown.Rect = if (r.clipped_code) .{
            .x = base_x - r.scroll_x,
            .y = target.box.y,
            .w = @max(r.content_width, target.box.width - r.left_inset),
            .h = target.box.height,
        } else .{
            .x = base_x,
            .y = line.y,
            .w = @max(target.box.width - r.left_inset, 0),
            .h = line.height,
        };
        const clip_r: markdown.Rect = if (r.clipped_code) blk: {
            const view_w = if (r.view_width > 0)
                r.view_width
            else
                @max(target.box.width - r.left_inset, 0);
            const local: markdown.Rect = .{
                .x = base_x,
                .y = target.box.y,
                .w = view_w,
                .h = target.box.height,
            };
            const card_r = if (r.clip_box != .none)
                if (ctx.box_of(r.clip_box)) |cb| rect_of(cb) else lane_rect
            else
                lane_rect;
            break :blk local.intersect(card_r).intersect(lane_rect);
        } else lane_rect;
        const ch = markdown.clipped_hit_x(op_r, clip_r, p.x, mouse_y) orelse continue;
        if (!dragging) {
            const vis = op_r.intersect(clip_r);
            const pad_x: f32 = if (row.kind == .user_message)
                ctx.metrics.space(.lg) + 4
            else
                12;
            const pad_y = @max(4, band.height / 2);
            if (mouse_y < vis.y - pad_y or mouse_y > vis.y + vis.h + pad_y) continue;
            if (p.x < vis.x - pad_x or p.x > vis.x + vis.w + pad_x) continue;
        }
        if (ch.score >= best_score) continue;
        const at: u32 = if (r.line_box == .none and r.role == .mono) blk: {
            const cell_w = ctx.text_advance(.mono, " ");
            break :blk byte_at_mono_x(bytes, ch.local_x, cell_w);
        } else ymui.text_wrap.nearest_edge(ctx.measure.?, r.role, bytes, ch.local_x);
        var position = r.start;
        position.byte += at;
        best = .{ .box = r.box, .position = position };
        best_score = ch.score;
    }
    return best;
}

pub fn clear(s: *Selection, ctx: *Context) void {
    ctx.capture_release(s.capture);
    s.capture = .none;
    s.anchor = null;
    s.end = null;
}

fn is_word_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn word_bounds(bytes: []const u8, pos: u32) struct { u32, u32 } {
    if (bytes.len == 0) return .{ 0, 0 };
    const len: u32 = @intCast(bytes.len);
    var idx = @min(pos, len - 1);
    if (pos == len and idx > 0 and is_word_byte(bytes[idx - 1])) idx -= 1;
    const want_word = is_word_byte(bytes[idx]);
    var lo = idx;
    while (lo > 0 and is_word_byte(bytes[lo - 1]) == want_word and bytes[lo - 1] != '\n') {
        lo -= 1;
    }
    var hi = idx + 1;
    while (hi < len and is_word_byte(bytes[hi]) == want_word and bytes[hi] != '\n') {
        hi += 1;
    }
    return .{ lo, hi };
}

fn para_bounds(bytes: []const u8, pos: u32) struct { u32, u32 } {
    if (bytes.len == 0) return .{ 0, 0 };
    const len: u32 = @intCast(bytes.len);
    const idx = @min(pos, len - 1);
    var lo = idx;
    while (lo > 0 and bytes[lo - 1] != '\n') lo -= 1;
    var hi = idx;
    while (hi < len and bytes[hi] != '\n') hi += 1;
    return .{ lo, hi };
}

pub fn ordered(
    s: *const Selection,
    sources: Sources,
) ?struct { Position, Position } {
    const a = s.anchor orelse return null;
    const b = s.end orelse return null;
    if (a.source != b.source) return null;
    if (a.row != b.row and a.source != .body) return null;
    if (a.bytes(sources) == null or b.bytes(sources) == null) return null;
    const first, const last = if (a.before(b)) .{ a, b } else .{ b, a };
    if (first.row == last.row) {
        if (first.byte == last.byte) return null;
        return .{ first, last };
    }
    // Never bridge a tool or a hidden row.
    if (@backingInt(last.row) != @backingInt(first.row) + 1) return null;
    const head = sources.timeline.row(@backingInt(first.row)).body;
    if (first.byte == head.len and last.byte == 0) return null;
    return .{ first, last };
}

pub fn is_citable(s: *const Selection, sources: Sources) bool {
    if (s.capture != .none) return false;
    const first, const last = s.ordered(sources) orelse return false;
    return sources.timeline.row(@backingInt(first.row)).kind == .agent_message and
        sources.timeline.row(@backingInt(last.row)).kind == .agent_message;
}

/// The caret of the selection's end: its line's box, zero wide at the end byte.
/// reference: src/gui/app_select.odin:425-428 (`s.end`, the rect the Cite button sits by)
pub fn end_box(s: *const Selection, ctx: *Context, sources: Sources) ?Rect {
    _, const last = s.ordered(sources) orelse return null;
    const body = last.bytes(sources) orelse return null;
    var matched: ?Rect = null;
    for (s.runs[0..s.count]) |r| {
        if (r.start.row != last.row or r.start.source != last.source) continue;
        if (last.byte < r.start.byte or last.byte > r.end or r.end > body.len) continue;
        const b = ctx.box_of(r.box) orelse continue;
        const before = body[r.start.byte..last.byte];
        const advance = if (r.clipped_code or r.role == .mono)
            ctx.text_advance(.mono, before) - r.scroll_x
        else
            ctx.text_advance(r.role, before);
        matched = .{ .x = b.x + r.left_inset + advance, .y = b.y, .width = 0, .height = b.height };
    }
    return matched;
}

pub const Format = enum { plain, markdown };

/// Copies the current selection into `ctx.extras.clipboard`, returning `false` if empty or over
/// `COPY_BYTES_MAX` without leaving a partial write in `ctx.text`.
/// Plain text omits Markdown marks. Markdown keeps the selected source bytes.
/// reference: src/gui/app_select.odin:480 (clip_set of sel_text)
pub fn copy_selected(
    s: *const Selection,
    ctx: *Context,
    sources: Sources,
    format: Format,
) Error!bool {
    // Write into the free capacity of `ctx.text`; only a whole copy takes the bytes.
    const free = ctx.text.unusedCapacitySlice();
    var out: std.Io.Writer = .fixed(free[0..@min(free.len, view_file.COPY_BYTES_MAX)]);
    s.write_text(sources, &out, format) catch |err| switch (err) {
        error.WriteFailed => return false,
    };
    const size = out.end;
    if (size == 0) return false;
    const start: u32 = @intCast(ctx.text.items.len);
    ctx.text.items.len += size;
    ctx.extras.clipboard = .{ .start = start, .len = @intCast(size) };
    return true;
}

/// The selected text as the rows draw it, a blank line between two rows' texts: a reply's
/// Markdown marks do not show.
/// reference: src/gui/app_select.odin:386-402 (sel_text)
fn write_text(
    s: *const Selection,
    sources: Sources,
    out: *std.Io.Writer,
    format: Format,
) std.Io.Writer.Error!void {
    const first, const last = s.ordered(sources) orelse return;
    const first_i = @backingInt(first.row);
    const last_i = @backingInt(last.row);
    var i = first_i;
    while (i <= last_i) : (i += 1) {
        const row = sources.timeline.row(i);
        if (!selectable_kind(row.kind)) continue;
        const lo: u32 = if (i == first_i) first.byte else 0;
        const body = sources.view.selection_text(row, first.source) orelse return;
        const hi: u32 = if (i == last_i) last.byte else @intCast(body.len);
        if (lo >= hi) continue;
        const before = out.end;
        if (before > 0) try out.writeAll("\n\n");
        const text_start = out.end;
        if (format == .plain and row.kind == .agent_message) {
            try markdown.write_plain(row.body, lo, hi, out);
        } else {
            try out.writeAll(body[lo..hi]);
        }
        if (out.end == text_start) out.end = before;
    }
}

/// The plain text of a selection that a cite takes: at most the composer's cite buffer.
const CITE_PLAIN_BYTES_MAX = 8192;

/// Formats the selected text into `out` as a Markdown blockquote (`> line\n\n`) for citations.
/// The text is what the rows draw: a reply's Markdown marks do not show.
/// reference: src/gui/app_select.odin:386-402 (sel_text), 488-499 (cite_body), 554-558
pub fn write_cite_body(
    s: *const Selection,
    sources: Sources,
    out: *std.Io.Writer,
) std.Io.Writer.Error!bool {
    var plain_buffer: [CITE_PLAIN_BYTES_MAX]u8 = undefined;
    var plain: std.Io.Writer = .fixed(&plain_buffer);
    try s.write_text(sources, &plain, .plain);
    const text = std.mem.trim(u8, plain.buffered(), " \t\r\n");
    if (text.len == 0) return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (line.len > 0) {
            try out.writeAll("> ");
            try out.writeAll(line);
        } else {
            try out.writeByte('>');
        }
        try out.writeByte('\n');
    }
    try out.writeByte('\n');
    return true;
}

fn hits_skip(s: *const Selection, ctx: *const Context, p: Point) bool {
    for (s.skips[0..s.skip_count]) |skip_id| {
        if (ctx.target_of(skip_id)) |target| {
            if (target.box.contains(p)) return true;
        }
    }
    return false;
}

/// Find and the active pane get first refusal. Pointer and key events then run in input order.
pub fn input(
    s: *Selection,
    ctx: *Context,
    sources: Sources,
    list: ymui.Id,
    cursor: *?u32,
    cursor_pointed: *bool,
    enabled: bool,
) Error!void {
    s.edge = 0;
    if (s.anchor == null and s.capture != .none) s.clear(ctx);
    if (!enabled or ctx.metrics.unit != .pixel or list == .none) {
        s.clear(ctx);
        return;
    }
    if (s.anchor) |anchor| {
        if (anchor.bytes(sources) == null) {
            // The pressed row no longer occupies this index. Do not copy its replacement.
            if (cursor.* == @backingInt(anchor.row)) cursor.* = null;
            s.clear(ctx);
        } else if (s.end) |end| {
            if (end.bytes(sources) == null) s.clear(ctx);
        }
    }
    const lane = ctx.target_of(list) orelse {
        s.clear(ctx);
        return;
    };
    if (s.capture != .none and ctx.capture != s.capture) s.clear(ctx);
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                if (mouse.action == .press) {
                    if (s.skips_full or s.hits_skip(ctx, mouse.position)) continue;
                    s.clear(ctx);
                    if (ctx.match(event, lane, @src()) != .yes) continue;
                    const at = s.hit(ctx, sources, lane.box, mouse.position, false) orelse
                        continue;
                    // A press moves no view (src/gui/app_select.odin:438, sel_post): a cursor
                    // on a long row reveals its top, which scrolls the pressed line away and
                    // ends the drag. A click with no range puts the cursor on release.
                    const row_i = @backingInt(at.position.row);
                    if (mouse.clicks == 2 or mouse.clicks == 3) {
                        cursor.* = row_i;
                        cursor_pointed.* = true;
                        const body = at.position.bytes(sources) orelse continue;
                        const lo, const hi = if (mouse.clicks == 2)
                            word_bounds(body, at.position.byte)
                        else
                            para_bounds(body, at.position.byte);
                        if (hi > lo) {
                            s.anchor = .{
                                .row = at.position.row,
                                .revision = at.position.revision,
                                .source = at.position.source,
                                .byte = lo,
                            };
                            s.end = .{
                                .row = at.position.row,
                                .revision = at.position.revision,
                                .source = at.position.source,
                                .byte = hi,
                            };
                        }
                    } else {
                        s.anchor = at.position;
                        // The list holds the drag: the pressed line can scroll out of view.
                        s.capture = list;
                        ctx.capture_set(list);
                    }
                } else {
                    if (s.capture == .none) continue;
                    // A release past an edge keeps the end that the drag left there
                    // (src/gui/app_select.odin:470): a press and release is still a click.
                    const y = mouse.position.y;
                    if (y >= lane.box.y and y <= lane.box.y + lane.box.height) {
                        s.extend(ctx, sources, lane, mouse.position);
                    }
                    ctx.capture_release(s.capture);
                    s.capture = .none;
                    if (s.ordered(sources) == null) {
                        // A click: the pane's Copy takes the row, and the view stays in place.
                        if (s.anchor) |anchor| {
                            cursor.* = @backingInt(anchor.row);
                            cursor_pointed.* = true;
                        }
                        s.clear(ctx);
                    }
                }
            },
            .motion => |motion| {
                if (s.capture == .none or motion.button != .left) continue;
                s.extend(ctx, sources, lane, motion.position);
            },
            .key => |key| {
                if (s.anchor == null) continue;
                const letter_c = key.code == .codepoint and key.codepoint == 'c';
                if (key.code == .escape and key.mods.is_none()) {
                    s.clear(ctx);
                } else if (letter_c and key.mods.is_command()) {
                    if (s.ordered(sources) == null) {
                        s.clear(ctx);
                        continue;
                    }
                    // Reject an oversized range once, without falling back to a whole-row copy.
                    if (!try s.copy_selected(ctx, sources, .plain)) s.clear(ctx);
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
    // reference: src/gui/app_select.odin:456-468 (past the top or bottom, the drag scrolls that
    // way each frame, and the end follows the text at that edge)
    if (s.capture != .none) {
        const top = lane.box.y;
        const bottom = lane.box.y + lane.box.height;
        if (ctx.pointer.y < top) s.edge = ctx.pointer.y - top;
        if (ctx.pointer.y > bottom) s.edge = ctx.pointer.y - bottom;
        if (s.edge != 0) s.extend(ctx, sources, lane, ctx.pointer);
    }
}

fn extend(
    s: *Selection,
    ctx: *Context,
    sources: Sources,
    lane: ymui.context.Target,
    p: Point,
) void {
    // While dragging, the hit takes a pointer past the top or bottom at that edge.
    const at = s.hit(ctx, sources, lane.box, p, true) orelse {
        s.end = null;
        return;
    };
    s.end = at.position;
}

// reference: src/gui/app_select.odin:387-404 (selection text cap and atomic clipboard write)
test "timeline selection: refuse a copy over the byte cap without a partial write" {
    const t = std.testing;
    const ctx = try Context.create(t.allocator, .{});
    defer ctx.destroy(t.allocator);
    var timeline: model.Timeline = .init(t.allocator);
    defer timeline.deinit();
    const sources: Sources = .{ .timeline = &timeline, .view = &.{} };
    const head = try t.allocator.alloc(u8, view_file.COPY_BYTES_MAX);
    defer t.allocator.free(head);
    @memset(head, 'a');
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const json_a = try std.fmt.allocPrint(
        arena.allocator(),
        "{{\"seq\":1,\"session\":\"s\",\"type\":\"item.completed\",\"data\":{{\"id\":\"u1\"," ++
            "\"kind\":\"user_message\",\"status\":\"completed\",\"data\":{{\"text\":\"{s}\"}}}}}}",
        .{head},
    );
    const json_b =
        \\{"seq":2,"session":"s","type":"item.completed","data":{"id":"u2",
        \\"kind":"user_message","status":"completed","data":{"text":"b"}}}
    ;
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    _ = try timeline.apply(
        arena.allocator(),
        try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(), json_a, opts),
    );
    _ = try timeline.apply(
        arena.allocator(),
        try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(), json_b, opts),
    );
    var sel: Selection = .{
        .anchor = .{ .row = .of(0), .revision = timeline.row_revision(0), .byte = 0 },
        .end = .{ .row = .of(1), .revision = timeline.row_revision(1), .byte = 1 },
    };
    try t.expect(!try sel.copy_selected(ctx, sources, .plain));
    try t.expectEqual(0, ctx.text.items.len);
    try t.expectEqual(null, ctx.extras.clipboard);

    sel.end = .{ .row = .of(0), .revision = timeline.row_revision(0), .byte = 1 };
    try t.expect(try sel.copy_selected(ctx, sources, .plain));
    try t.expectEqualStrings("a", ctx.event_text(ctx.extras.clipboard.?));
}

// reference: src/gui/app_select.odin:441-445,488-499 (word_at double-click & cite_body blockquote)
test "timeline selection: word_bounds and write_cite_body match reference" {
    const t = std.testing;
    const text = "Alpha beta gamma delta.";
    const lo, const hi = word_bounds(text, 12);
    try t.expectEqualStrings("gamma", text[lo..hi]);

    var timeline: model.Timeline = .init(t.allocator);
    defer timeline.deinit();
    const sources: Sources = .{ .timeline = &timeline, .view = &.{} };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const ev =
        \\{"seq":1,"session":"s","type":"item.completed","data":{"id":"a1",
        \\"kind":"agent_message","status":"completed",
        \\"data":{"text":"Alpha beta gamma delta.\n\nSecond paragraph here.\n"}}}
    ;
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    _ = try timeline.apply(
        arena.allocator(),
        try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(), ev, opts),
    );
    const sel: Selection = .{
        .anchor = .{ .row = .of(0), .revision = timeline.row_revision(0), .byte = 0 },
        .end = .{ .row = .of(0), .revision = timeline.row_revision(0), .byte = 47 },
    };
    try t.expect(sel.is_citable(sources));
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try t.expect(try sel.write_cite_body(sources, &w));
    try t.expectEqualStrings(
        "> Alpha beta gamma delta.\n>\n> Second paragraph here.\n\n",
        w.buffered(),
    );
}

// reference: src/gui/app_select.odin:554-562 (cite_selection quotes sel_text, the drawn text
// of the Markdown: md_plain at src/gui/app_select.odin:335-353 drops the `**` marks)
test "timeline selection: a cite of Markdown quotes the drawn text, not its marks" {
    const t = std.testing;
    var timeline: model.Timeline = .init(t.allocator);
    defer timeline.deinit();
    const sources: Sources = .{ .timeline = &timeline, .view = &.{} };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const ev =
        \\{"seq":1,"session":"s","type":"item.completed","data":{"id":"a1",
        \\"kind":"agent_message","status":"completed",
        \\"data":{"text":"**Plugin openai-codex** (CXP) carrega.\n\n- **Provider:** dá"}}}
    ;
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    _ = try timeline.apply(
        arena.allocator(),
        try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(), ev, opts),
    );
    const body = timeline.row(0).body;
    const sel: Selection = .{
        .anchor = .{ .row = .of(0), .revision = timeline.row_revision(0), .byte = 0 },
        .end = .{
            .row = .of(0),
            .revision = timeline.row_revision(0),
            .byte = @intCast(body.len),
        },
    };
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try t.expect(try sel.write_cite_body(sources, &w));
    try t.expectEqualStrings(
        "> Plugin openai-codex (CXP) carrega.\n>\n> Provider: dá\n\n",
        w.buffered(),
    );
}

// reference: src/gui/app_select_test.odin:32-42 (md_plain: the drawn texts, a blank line for
// a paragraph break, a code block's lines and tabs) and src/gui/app_select.odin:480 (Copy
// puts sel_text on the clipboard)
test "timeline selection: copy of Markdown copies the drawn text, not its marks" {
    const t = std.testing;
    const ctx = try Context.create(t.allocator, .{});
    defer ctx.destroy(t.allocator);
    var timeline: model.Timeline = .init(t.allocator);
    defer timeline.deinit();
    const sources: Sources = .{ .timeline = &timeline, .view = &.{} };
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const ev =
        \\{"seq":1,"session":"s","type":"item.completed","data":{"id":"a1",
        \\"kind":"agent_message","status":"completed",
        \\"data":{"text":"Some **bold** text\n\n\n\n```\na\n\tb\n```\n"}}}
    ;
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    _ = try timeline.apply(
        arena.allocator(),
        try std.json.parseFromSliceLeaky(wire.Event, arena.allocator(), ev, opts),
    );
    const body = timeline.row(0).body;
    var sel: Selection = .{
        .anchor = .{ .row = .of(0), .revision = timeline.row_revision(0), .byte = 0 },
        .end = .{
            .row = .of(0),
            .revision = timeline.row_revision(0),
            .byte = @intCast(body.len),
        },
    };
    try t.expect(try sel.copy_selected(ctx, sources, .plain));
    try t.expectEqualStrings(
        "Some bold text\n\na\n\tb",
        ctx.event_text(ctx.extras.clipboard.?),
    );

    sel.anchor.?.byte = 2;
    sel.end.?.byte = 9;
    try t.expect(try sel.copy_selected(ctx, sources, .plain));
    try t.expectEqualStrings("me bo", ctx.event_text(ctx.extras.clipboard.?));
    try t.expect(try sel.copy_selected(ctx, sources, .markdown));
    try t.expectEqualStrings("me **bo", ctx.event_text(ctx.extras.clipboard.?));
}
