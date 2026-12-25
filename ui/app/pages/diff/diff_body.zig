//! Layout and input for the rows between file headers. Keep hit boxes for the visible window
//! only. A large patch must not allocate one layout element for each source line.
const std = @import("std");
const titan = @import("titan");
const patch = @import("diff_patch.zig");
const sel = @import("diff_selection.zig");
const timeline_view = @import("../chat/timeline/timeline_view.zig");
const Marks = @import("diff_find.zig").Marks;

const Error = titan.context.Error;
const Color = titan.command.ColorToken;
const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const VISIBLE_MAX = 512;
pub const Side = sel.Side;
const COMMENT_BYTES_MAX = 4096;
const ADD_LABEL = "Add to prompt";
const NOW_LABEL = "Prompt";
const CANCEL_LABEL = "Cancel";
const KEYS_HINT = "⌘Enter";
/// Logical height of the comment box under the selected lines, with its margins
/// (reference: src/gui/app_diff_sel.odin:63, SEL_BOX_H).
const COMMENT_BOX_HEIGHT: f32 = 128;
/// Logical height of the floating selection action bar (reference: src/gui/app_diff_sel.odin:64).
const SEL_BAR_HEIGHT: f32 = 28;
/// Logical mono line advance, including leading. Keep the fractional part across rows.
const HUNK_LINE_PT = 19.5;

pub const Geometry = struct {
    pitch: f32,
    advance: f32,
    bar: f32,
    number_pad: f32,
    separator: f32,
    text_pad: f32,
    number_lead: f32,

    pub fn of(ctx: *const Context, code_font: i32) Geometry {
        // A pen advances fractionally between glyphs, even when a whole label is rounded.
        const advance = ctx.text_advance(.mono, "0");
        const scale = ctx.metrics.line / 20;
        const pixel = ctx.metrics.unit == .pixel;
        const pitch = if (pixel) blk: {
            if (code_font == @import("../../layouts/shell/spacing.zig").CODE_FONT_DEFAULT) {
                break :blk HUNK_LINE_PT * scale;
            }
            break :blk ctx.text_size(.mono, "0").height;
        } else 1;
        return .{
            .pitch = pitch,
            .advance = @max(1, advance),
            .bar = if (pixel) 3 * scale else 1,
            .number_pad = if (pixel) 8 * scale else 0,
            .separator = if (pixel) 2 * scale else 1,
            .text_pad = if (pixel) 8 * scale else 1,
            .number_lead = if (pixel) @max(8 * scale, advance + 1 - 3 * scale) else 0,
        };
    }

    pub fn gutter(g: Geometry, digits: u8) f32 {
        return g.bar + g.number_lead + g.number_pad + @as(f32, @floatFromInt(digits)) * g.advance;
    }
};

/// Monospace columns that fit in a pane or split side `width` wide, after its gutter.
pub fn code_columns(g: Geometry, width: f32, digits: u8, pixel: bool) u32 {
    const lead = g.gutter(digits) + g.separator + g.text_pad;
    const right_pad = if (pixel) g.text_pad else 0;
    const avail = width - lead - right_pad;
    if (avail <= g.advance) return 1;
    return @max(1, @as(u32, @intFromFloat(@floor(avail / g.advance))));
}

/// Display columns of tab-expanded UTF-8 text (one column per codepoint).
pub fn display_columns(text: []const u8) u32 {
    var count: u32 = 0;
    for (text) |c| {
        if ((c & 0xc0) != 0x80) count += 1;
    }
    return count;
}

/// Byte offset after advancing up to `cols` codepoints from UTF-8 boundary `start`.
fn advance_columns(text: []const u8, start: u32, cols: u32) u32 {
    var pos: usize = start;
    var taken: u32 = 0;
    while (pos < text.len and taken < cols) {
        pos += 1;
        while (pos < text.len and (text[pos] & 0xc0) == 0x80) pos += 1;
        taken += 1;
    }
    return @intCast(pos);
}

/// Next wrap break byte offset from UTF-8 boundary `start` within `cols` monospace columns.
/// Prefers breaking after a space that follows non-space content; falls back to `cols` columns
/// for tokens wider than `cols`. Never drops bytes so `[start..end)` partitions `text`.
pub fn next_wrap_end(text: []const u8, start: u32, cols: u32) u32 {
    if (start >= text.len) return @intCast(text.len);
    if (cols == 0) return @intCast(text.len);
    const hard_end = advance_columns(text, start, cols);
    if (hard_end >= text.len or text[hard_end] == ' ') return hard_end;
    var first_non_space: usize = start;
    while (first_non_space < hard_end and text[first_non_space] == ' ') first_non_space += 1;
    if (first_non_space >= hard_end) return hard_end;
    var pos: usize = hard_end;
    while (pos > first_non_space) {
        pos -= 1;
        if (text[pos] == ' ') return @intCast(pos + 1);
    }
    return hard_end;
}

/// Visual rows required to wrap tab-expanded `text` at `cols` columns; at least one.
pub fn visual_lines(text: []const u8, cols: u32) u32 {
    if (cols == 0 or text.len == 0) return 1;
    var count: u32 = 0;
    var pos: u32 = 0;
    while (pos < text.len) {
        const next = next_wrap_end(text, pos, cols);
        std.debug.assert(next > pos);
        pos = next;
        count += 1;
    }
    return @max(1, count);
}

/// Display column in tab-expanded `display` corresponding to `(visual_row, visual_col)`.
fn wrapped_display_col(display: []const u8, wrap_cols: u32, visual_row: u32, visual_col: u32) u32 {
    var pos: u32 = 0;
    var row_idx: u32 = 0;
    while (row_idx < visual_row and pos < display.len) : (row_idx += 1) {
        const next = next_wrap_end(display, pos, wrap_cols);
        std.debug.assert(next > pos);
        pos = next;
    }
    const seg_start = pos;
    const seg_end = if (seg_start < display.len)
        next_wrap_end(display, seg_start, wrap_cols)
    else
        seg_start;
    const start_col = display_columns(display[0..seg_start]);
    const seg_cols = display_columns(display[seg_start..seg_end]);
    return start_col + @min(visual_col, seg_cols);
}

/// Logical diameter of the hovered row's round `+` selection marker
/// (reference: src/gui/app_diff.odin:32, DIFF_PLUS_D).
const PLUS_DIAMETER: f32 = 14;
/// Logical arm length and thickness of the `+` cross inside the marker
/// (reference: src/gui/app_diff_sel.odin:168).
const PLUS_ARM_LENGTH: f32 = 8;
const PLUS_ARM_THICKNESS: f32 = 1.5;

/// What the selection asks the app for in a frame.
pub const Pick = enum(u8) {
    none,
    /// Add the lines and the comment to the composer.
    add,
    /// Send the lines and the comment as a prompt now.
    send,
};

pub const LineOptions = struct {
    marks: Marks = .{},
    shift: f32 = 0,
    /// 0 = wrap off (one visual row); > 0 = wrap at this many monospace columns.
    wrap_cols: u32 = 0,
    /// First visual row of this line to draw (0 unless scrolled partway into a wrapped line).
    first_visual: u32 = 0,
    /// Maximum visual rows to draw (0 = all remaining visual rows).
    max_visual: u32 = 0,
    /// Minimum visual rows to fill (split view alignment when the other side is taller).
    pad_to_visual: u32 = 0,
    /// Column cap when wrap is off inside a fixed-width split side.
    clip_cols: u32 = 0,
    /// Fixed width in px for a split side (null = 100% width for stacked).
    width: ?f32 = null,
    /// The list's width when the line fills it (`width` is null): the row cache keys on it.
    list_width: ?f32 = null,
    /// Horizontal offset of this side inside the list box.
    x: f32 = 0,
    side: Side = .stacked,
    /// Distinct left/right tags when drawing a split pair.
    split_side_id: bool = false,
};

const Hit = struct {
    row: u32,
    file: u32,
    y: f32,
    height: f32,
    x: f32 = 0,
    width: f32 = std.math.inf(f32),
    text_x: f32,
    /// The width of the code cut at the left by the file's sideways scroll.
    skip_x: f32 = 0,
    /// Columns per visual row when wrap is on, else 0.
    wrap_cols: u32 = 0,
    /// Visual sub-row index at `y` (0 unless top of a wrapped line scrolled off).
    first_visual: u32 = 0,
    side: Side = .stacked,
};

const SkipBand = struct {
    y: f32,
    height: f32,
};

pub const Body = struct {
    revealed_row: ?u32 = null,
    hits: [VISIBLE_MAX]Hit = undefined,
    count: u16 = 0,
    selection: ?sel.Selection = null,
    selection_card: ?titan.metrics.Rect = null,
    skip_bands: [VISIBLE_MAX]SkipBand = undefined,
    skip_count: u16 = 0,
    skips_full: bool = false,
    drag_mode: titan.selection.DragMode = .char,
    press_pos: titan.event.Point = .{ .x = 0, .y = 0 },
    drag_moved: bool = false,
    unit_anchor_row: u32 = 0,
    unit_anchor_lo: u32 = 0,
    unit_anchor_hi: u32 = 0,
    click_tracker: titan.selection.ClickTracker = .{},
    hovered_row: ?u32 = null,
    hovered_plus: bool = false,
    comment_bytes: [COMMENT_BYTES_MAX]u8 = undefined,
    comment_len: u32 = 0,
    comment_open: bool = false,
    /// Prompt opened the box: Prompt is its primary button, else Add to prompt.
    comment_now: bool = false,
    comment_focus: bool = false,
    /// The choice of this frame: the toolbar, the box or Cmd+Enter.
    pick: Pick = .none,
    /// True when the user clicked the Copy lines action on the floating selection pill.
    wants_copy: bool = false,
    first: u32 = 0,
    /// The pixels of row `top_row` above the view; they count only while it is the first row.
    top_px: f32 = 0,
    top_row: u32 = 0,
    /// The pixels of this frame's wheel that the view did not apply yet.
    wheel_px: f32 = 0,
    /// The list row above the open comment box, and the height of the box.
    comment_row: ?u32 = null,
    comment_px: f32 = 0,
    wheel_remainder: f32 = 0,
    /// The file under the pointer of this frame's sideways wheel, and the wheel's sum in lines.
    sideways_file: ?u32 = null,
    sideways: f32 = 0,

    const InputSource = union(enum) {
        diff: *const patch.Store,
        file: struct { source: []const u8, lines: []const u32, active: *?u32 },

        fn row_bytes(src: InputSource, row: u32) []const u8 {
            return switch (src) {
                .diff => |store| store.original(row),
                .file => |file| sel.line_slice(file.source, file.lines, row),
            };
        }

        fn display_bytes(src: InputSource, row: u32) []const u8 {
            return switch (src) {
                .diff => |store| store.text(row),
                .file => |file| sel.line_slice(file.source, file.lines, row),
            };
        }
    };

    /// The position of the list: its first row, and the pixels of that row above the view.
    pub fn top(body: *const Body) titan.scroll.Top {
        return .{
            .row = body.first,
            .px = if (body.top_row == body.first) body.top_px else 0,
        };
    }

    /// Moves the list to `to`, at most to `end`.
    pub fn set_top(body: *Body, to: titan.scroll.Top, end: titan.scroll.Top) void {
        const past = to.row > end.row or (to.row == end.row and to.px > end.px);
        const next = if (past) end else to;
        body.first = next.row;
        body.top_row = next.row;
        body.top_px = next.px;
    }

    /// Moves the list by the pixels of this frame's wheel.
    pub fn apply_wheel(
        body: *Body,
        ctx: *const Context,
        heights: titan.scroll.RowHeights,
        end: titan.scroll.Top,
    ) void {
        if (body.wheel_px == 0) return;
        body.set_top(heights.moved(ctx, body.top(), body.wheel_px, end), end);
        body.wheel_px = 0;
    }

    /// The height of the comment box under list row `row`; 0: no box there.
    pub fn comment_height(body: *const Body, row: u32) f32 {
        if (!body.comment_open or body.comment_row != row) return 0;
        return body.comment_px;
    }

    /// Keeps the place of the comment box of `height` that was drawn under list row `row`.
    pub fn note_comment(body: *Body, row: u32, height: f32) void {
        if (height <= 0) return;
        body.comment_row = row;
        body.comment_px = height;
    }
    pub fn input(
        body: *Body,
        ctx: *Context,
        id: titan.Id,
        store: *const patch.Store,
        g: Geometry,
        hit_box: ?titan.metrics.Rect,
    ) void {
        body.input_source(ctx, id, .{ .diff = store }, g, hit_box);
    }

    /// Pointer and wheel input for a plain source file (src/gui/app_files.odin:655-696, 743-777).
    pub fn input_file(
        body: *Body,
        ctx: *Context,
        id: titan.Id,
        source: []const u8,
        lines: []const u32,
        g: Geometry,
        active_line: *?u32,
        hit_box: ?titan.metrics.Rect,
    ) void {
        body.input_source(
            ctx,
            id,
            .{ .file = .{ .source = source, .lines = lines, .active = active_line } },
            g,
            hit_box,
        );
    }

    pub fn clear_skips(body: *Body) void {
        body.skip_count = 0;
        body.skips_full = false;
    }

    /// Record a list-local vertical band of interactive chrome (file headers and their buttons)
    /// whose presses must pass through to the header instead of starting a code selection.
    pub fn add_skip_band(body: *Body, y: f32, height: f32) void {
        if (height <= 0) return;
        if (body.skip_count >= body.skip_bands.len) {
            body.skips_full = true;
            return;
        }
        body.skip_bands[body.skip_count] = .{ .y = y, .height = height };
        body.skip_count += 1;
    }

    fn hits_skip(body: *const Body, ly: f32) bool {
        if (body.skips_full) return true;
        for (body.skip_bands[0..body.skip_count]) |band| {
            if (ly >= band.y and ly < band.y + band.height) return true;
        }
        return false;
    }

    const MatchedHit = struct {
        hit: Hit,
        source: []const u8,
        pos: sel.Position,
        on_gutter: bool,
    };

    fn match_hit(
        body: *const Body,
        target: titan.context.Target,
        src: InputSource,
        g: Geometry,
        position: titan.event.Point,
        side_filter: ?Side,
    ) ?MatchedHit {
        if (body.count == 0) return null;
        const lx = position.x - target.box.x;
        const ly = position.y - target.box.y;
        const wanted_side: ?Side = side_filter orelse blk: {
            for (body.hits[0..body.count]) |hit| {
                if (std.math.isFinite(hit.width) and lx >= hit.x and lx < hit.x + hit.width) {
                    break :blk hit.side;
                }
            }
            break :blk null;
        };
        const pane_clip: titan.metrics.Rect = .{
            .x = 0,
            .y = 0,
            .width = @max(1, target.box.width),
            .height = @max(1, target.box.height),
        };
        var matcher = titan.selection.HitMatcher.init(.{ .x = lx, .y = ly });
        for (body.hits[0..body.count], 0..) |hit, i| {
            if (wanted_side) |side| {
                if (hit.side != side) continue;
            }
            const side_right = if (std.math.isFinite(hit.width))
                @min(target.box.width, hit.x + hit.width)
            else
                target.box.width;
            const code_w = @max(1, side_right - hit.text_x);
            const op: titan.metrics.Rect = .{
                .x = hit.text_x - hit.skip_x,
                .y = hit.y,
                .width = code_w + hit.skip_x,
                .height = hit.height,
            };
            const clip: titan.metrics.Rect = .{
                .x = hit.text_x,
                .y = pane_clip.y,
                .width = code_w,
                .height = pane_clip.height,
            };
            matcher.consider(@intCast(i), op, clip);
        }
        const found = matcher.finish() orelse return null;
        const hit = body.hits[found.index];
        const source = src.row_bytes(hit.row);
        const above_first = matcher.is_above_first();
        const below_last = matcher.is_below_last();
        const byte: u32 = if (above_first)
            0
        else if (below_last)
            @intCast(source.len)
        else if (hit.wrap_cols > 0) blk: {
            const max_sub: u32 = @intFromFloat(@max(0, @floor((hit.height - 0.5) / g.pitch)));
            const raw_sub: u32 = @intFromFloat(@floor(@max(0, ly - hit.y) / g.pitch));
            const visual_row = hit.first_visual + @min(raw_sub, max_sub);
            const visual_col: u32 = @intFromFloat(@round(@max(0, found.local_x) / g.advance));
            const col = wrapped_display_col(
                src.display_bytes(hit.row),
                hit.wrap_cols,
                visual_row,
                visual_col,
            );
            break :blk sel.byte_at(source, col);
        } else blk: {
            const col: u32 = @intFromFloat(@round(@max(0, found.local_x) / g.advance));
            break :blk sel.byte_at(source, col);
        };
        const in_band = ly >= hit.y and ly < hit.y + hit.height;
        const on_gutter = in_band and lx >= hit.x and lx < hit.text_x;
        return .{
            .hit = hit,
            .source = source,
            .pos = .{ .row = hit.row, .byte = byte },
            .on_gutter = on_gutter,
        };
    }

    fn extend_selection(body: *Body, s: *sel.Selection, matched: MatchedHit) void {
        if (s.file != matched.hit.file or s.side != matched.hit.side) return;
        if (s.lines or body.drag_mode == .char) {
            s.end = matched.pos;
            return;
        }
        const bounds: [2]u32 = if (body.drag_mode == .word)
            sel.word(matched.source, matched.pos.byte)
        else
            .{ 0, @intCast(matched.source.len) };
        const hit_lo: sel.Position = .{ .row = matched.hit.row, .byte = bounds[0] };
        const hit_hi: sel.Position = .{ .row = matched.hit.row, .byte = bounds[1] };
        const unit_lo: sel.Position = .{ .row = body.unit_anchor_row, .byte = body.unit_anchor_lo };
        const unit_hi: sel.Position = .{ .row = body.unit_anchor_row, .byte = body.unit_anchor_hi };
        const before_unit = hit_lo.row < unit_lo.row or
            (hit_lo.row == unit_lo.row and hit_lo.byte < unit_lo.byte);
        if (before_unit) {
            s.anchor = unit_hi;
            s.end = hit_lo;
        } else {
            s.anchor = unit_lo;
            const after = hit_hi.row > unit_hi.row or
                (hit_hi.row == unit_hi.row and hit_hi.byte > unit_hi.byte);
            s.end = if (after) hit_hi else unit_hi;
        }
    }

    fn input_source(
        body: *Body,
        ctx: *Context,
        id: titan.Id,
        src: InputSource,
        g: Geometry,
        hit_box: ?titan.metrics.Rect,
    ) void {
        const target = ctx.target_of(id) orelse return;
        if (body.comment_open) return;
        for (ctx.frame_events()) |*event| {
            if (event.data == .focus_lost and ctx.capture == id) {
                if (body.selection) |*s| s.dragging = false;
                ctx.capture_release(id);
                continue;
            }
            if (ctx.match(event, target, @src()) != .yes) continue;
            const position = switch (event.data) {
                .wheel => |wheel| {
                    const down, const right = titan.scroll.wheel_axes(wheel);
                    var moved = false;
                    if (right != 0) {
                        const lx = wheel.position.x - target.box.x;
                        const ly = wheel.position.y - target.box.y;
                        for (body.hits[0..body.count]) |hit| {
                            if (ly < hit.y or ly >= hit.y + hit.height) continue;
                            if (lx < hit.x or lx >= hit.x + hit.width) continue;
                            if (hit.wrap_cols == 0) {
                                body.sideways_file = hit.file;
                                body.sideways += right;
                                moved = true;
                            }
                            break;
                        }
                    }
                    if (down != 0) {
                        if (down < 0 and body.first == 0 and body.top().px + body.wheel_px <= 0) {
                            body.wheel_remainder = 0;
                        } else if (ctx.metrics.unit == .pixel) {
                            const limit = titan.scroll.WHEEL_ROWS_MAX;
                            if (std.math.isFinite(down)) {
                                body.wheel_px += std.math.clamp(down, -limit, limit) * g.pitch;
                                moved = true;
                            }
                        } else {
                            const rows = titan.scroll.wheel_rows(&body.wheel_remainder, down);
                            const next = @as(i64, body.first) + rows;
                            const clamped: u32 = @intCast(
                                std.math.clamp(next, 0, std.math.maxInt(u32)),
                            );
                            if (clamped != body.first or rows == 0) {
                                body.first = clamped;
                                moved = true;
                            }
                        }
                    }
                    if (moved) {
                        ctx.handle(event, @src());
                        ctx.refresh(@src());
                    }
                    continue;
                },
                .mouse => |mouse| if (mouse.button == .left) mouse.position else continue,
                .motion => |motion| if (motion.button == .left) motion.position else continue,
                else => continue,
            };
            const is_press = event.data == .mouse and event.data.mouse.action == .press;
            const is_release = event.data == .mouse and event.data.mouse.action == .release;
            if (is_press) {
                if (hit_box) |box| {
                    if (!box.contains(position)) continue;
                }
                const lx = position.x - target.box.x;
                const ly = position.y - target.box.y;
                if (body.selection_card) |card| {
                    if (card.contains(.{ .x = lx, .y = ly })) continue;
                }
                if (body.hits_skip(ly)) continue;
            }
            if (is_press) {
                const matched = body.match_hit(target, src, g, position, null) orelse continue;
                const mouse = event.data.mouse;
                const clicks = body.click_tracker.resolve(mouse.clicks, ctx.now_ms, position);
                const lines_pick = matched.on_gutter;
                if (src == .file and !lines_pick) src.file.active.* = matched.hit.row;
                var shift_extended = false;
                if (mouse.mods.shift and body.selection != null and
                    body.selection.?.file == matched.hit.file and
                    body.selection.?.side == matched.hit.side and
                    body.selection.?.lines == lines_pick)
                {
                    body.selection.?.end = matched.pos;
                    body.selection.?.dragging = true;
                    body.drag_mode = .char;
                    body.drag_moved = true;
                    shift_extended = true;
                } else if (body.selection) |s| {
                    const same_line = s.anchor.row == matched.hit.row and
                        s.end.row == matched.hit.row and s.side == matched.hit.side;
                    if (lines_pick and s.lines and same_line) {
                        body.clear_selection();
                    } else {
                        body.selection = new_selection(
                            matched.hit.file,
                            matched.pos,
                            lines_pick,
                            matched.hit.side,
                        );
                    }
                } else {
                    body.selection = new_selection(
                        matched.hit.file,
                        matched.pos,
                        lines_pick,
                        matched.hit.side,
                    );
                }
                if (body.selection) |*s| {
                    body.press_pos = position;
                    if (!shift_extended) {
                        if (clicks == 2 and !lines_pick) {
                            const bounds = sel.word(matched.source, matched.pos.byte);
                            body.drag_mode = .word;
                            body.drag_moved = true;
                            body.unit_anchor_row = matched.hit.row;
                            body.unit_anchor_lo = bounds[0];
                            body.unit_anchor_hi = bounds[1];
                            s.anchor.byte = bounds[0];
                            s.end.byte = bounds[1];
                        } else if (clicks >= 3 and !lines_pick) {
                            // A triple click on code selects the line's text, not a line pick
                            // (src/gui/app_diff_text.odin:145-149).
                            body.drag_mode = .para;
                            body.drag_moved = true;
                            body.unit_anchor_row = matched.hit.row;
                            body.unit_anchor_lo = 0;
                            body.unit_anchor_hi = @intCast(matched.source.len);
                            s.anchor.byte = 0;
                            s.end.byte = @intCast(matched.source.len);
                        } else {
                            body.drag_mode = .char;
                            body.drag_moved = lines_pick;
                        }
                    }
                    ctx.capture_set(id);
                }
                ctx.handle(event, @src());
                ctx.refresh(@src());
                continue;
            }
            if (body.selection) |*s| {
                if (s.dragging) {
                    if (body.drag_mode == .char and !body.drag_moved) {
                        if (titan.selection.past_drag_threshold(body.press_pos, position)) {
                            body.drag_moved = true;
                        }
                    }
                    if (body.drag_moved) {
                        if (body.match_hit(target, src, g, position, s.side)) |matched| {
                            body.extend_selection(s, matched);
                        }
                    }
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                }
            }
            if (is_release) {
                if (body.selection) |*s| s.dragging = false;
                ctx.capture_release(id);
                ctx.refresh(@src());
            }
        }
        // Continuous auto-scroll when dragging past top or bottom edge, even while holding still.
        if (body.selection) |*s| {
            if (s.dragging and body.drag_moved and ctx.capture == id and body.count > 0) {
                const pointer = ctx.pointer_any();
                const edge = titan.selection.edge_delta(
                    pointer.y,
                    target.box.y,
                    target.box.y + target.box.height,
                );
                if (edge < 0 and (body.first > 0 or body.top().px > 0)) {
                    if (body.top().px > 0) body.top_px = 0 else body.first -= 1;
                    if (body.match_hit(target, src, g, pointer, s.side)) |matched| {
                        body.extend_selection(s, matched);
                    }
                    ctx.refresh(@src());
                } else if (edge > 0) {
                    body.first += 1;
                    if (body.match_hit(target, src, g, pointer, s.side)) |matched| {
                        body.extend_selection(s, matched);
                    }
                    ctx.refresh(@src());
                }
            }
        }
    }

    pub fn clear_selection(body: *Body) void {
        body.selection = null;
        body.close_comment();
    }

    fn close_comment(body: *Body) void {
        body.comment_open = false;
        body.comment_now = false;
        body.comment_focus = false;
        body.comment_len = 0;
    }

    pub fn comment(body: *const Body) []const u8 {
        return std.mem.trim(u8, body.comment_bytes[0..body.comment_len], " \t\r\n");
    }

    /// The action stays by the last selected row and does not change the scroll position.
    /// Sets `pick` for Cmd+Enter and the toolbar; the box under the lines is `draw_comment_box`.
    pub fn draw_selection(body: *Body, ctx: *Context, list: titan.Id, _: Geometry) Error!void {
        body.selection_card = null;
        body.pick = .none;
        body.wants_copy = false;
        const selection = body.selection orelse return;
        if (ctx.metrics.unit != .pixel) return;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.action != .press) continue;
            if (key.code == .escape and key.mods.is_none()) {
                if (body.comment_open) {
                    body.close_comment();
                } else if (selection.lines or !selection.is_empty()) {
                    body.clear_selection();
                } else continue;
                ctx.handle(event, @src());
                ctx.refresh(@src());
                return;
            }
            if (selection.lines and body.comment_open and key.code == .enter and
                key.mods.is_command())
            {
                ctx.handle(event, @src());
                // The primary button's action; Prompt needs a comment
                // (reference: src/gui/app_diff_sel.odin:296-297).
                if (!body.comment_now) {
                    body.pick = .add;
                } else if (body.comment().len > 0) body.pick = .send;
            }
        }
        if (!selection.lines or selection.dragging or body.comment_open) return;
        const box = ctx.box_of(list) orelse return;
        const last = @max(selection.anchor.row, selection.end.row);
        for (body.hits[0..body.count]) |hit| {
            if (hit.row != last or hit.side != selection.side or hit.y >= box.height) continue;
            const row_h = @min(hit.height, box.height - hit.y);
            return body.draw_selection_card(ctx, box, hit.y, row_h);
        }
    }

    fn draw_selection_card(
        body: *Body,
        ctx: *Context,
        list_box: titan.metrics.Rect,
        row_y: f32,
        pitch: f32,
    ) Error!void {
        const inset = ctx.metrics.gap(.lg);
        const gap_y = ctx.metrics.gap(.xs);
        const card_height = SEL_BAR_HEIGHT * ctx.metrics.line / 20;
        const max_width = list_box.width - 2 * inset;
        if (max_width <= 0 or card_height > list_box.height) return;
        const below = row_y + pitch + gap_y;
        const above = @max(0, row_y - card_height - gap_y);
        const y = if (below + card_height <= list_box.height) below else above;
        const id = try ctx.make_id(@src(), .none);
        const parent = ctx.scope.getLastOrNull() orelse .none;
        if (ctx.box_of(id)) |card_box| {
            body.selection_card = .{
                .x = card_box.x - list_box.x,
                .y = card_box.y - list_box.y,
                .width = card_box.width,
                .height = card_box.height,
            };
        } else {
            const fallback_w = @min(max_width, 12 * ctx.metrics.line);
            body.selection_card = .{
                .x = list_box.width - fallback_w - inset,
                .y = y,
                .width = fallback_w,
                .height = card_height,
            };
        }
        var declaration = titan.element.box_declaration(ctx, .{
            .direction = .row,
            .width = .fit,
            .width_max = max_width,
            .height = .{ .fixed = card_height },
            .padding_x = .xs,
            .padding_y = .none,
            .gap = .xs,
            .border = .thin,
            .border_color = .border_focus,
            .overlay_border = true,
            .radius = .card,
            .fill = .surface,
            .popup_shadow = true,
            .align_y = .center,
        });
        declaration.floating = .{
            .offset = .{ .x = -inset, .y = y },
            .attach_points = .{ .element = .right_top, .parent = .right_top },
            .attach_to = .parent,
            .clip_to = .attached_parent,
            .z_index = ctx.layer.z() + 3,
        };
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        try ctx.open(id, declaration, .{
            .parent = parent,
            .color = .surface,
            .fill_override = tokens.popover_bg,
            .border_color = .border_focus,
            .border_override = tokens.popover_border,
            .border = .thin,
            .radius = .card,
            .popup_shadow = true,
            .tag = try ctx.add_tag(id, "diff_selection_card"),
        });
        defer ctx.close();
        // Add to prompt and Prompt open the comment box; the opener's button is its primary.
        const add = try titan.Button.draw(ctx, @src(), ADD_LABEL, .{
            .tag = "diff_selection_add",
            .variant = .subtle,
            .size = .default,
            .role = .small,
            .icon = .plus,
        });
        const now = try titan.Button.draw(ctx, @src(), NOW_LABEL, .{
            .tag = "diff_selection_now",
            .variant = .subtle,
            .size = .default,
            .role = .small,
            .icon = .message_square,
        });
        const copy_lines = try titan.Button.draw(ctx, @src(), "Copy", .{
            .tag = "diff_selection_copy",
            .variant = .subtle,
            .size = .default,
            .role = .small,
            .icon = .copy,
        });
        if (copy_lines) {
            body.wants_copy = true;
            ctx.refresh(@src());
        }
        const close_id = try ctx.make_id(@src(), .none);
        const close = try titan.IconButton.draw(ctx, close_id, .close, .{
            .tag = "diff_selection_close",
            .shape = .control,
            .variant = .subtle,
            .size = .default,
            .accessible_label = "Clear selection",
        });
        if (close.fired()) {
            body.clear_selection();
            ctx.refresh(@src());
            return;
        }
        if (add or now) {
            body.comment_open = true;
            body.comment_now = now;
            body.comment_focus = true;
            ctx.refresh(@src());
        }
    }

    /// The comment box under the last selected row, in the list's flow: the rows after it move
    /// down by the returned height (reference: src/gui/app_diff.odin:962-964 and
    /// src/gui/app_diff_sel.odin:248-256).
    pub fn draw_comment_box(body: *Body, ctx: *Context, row: u32) Error!f32 {
        if (!body.comment_open or ctx.metrics.unit != .pixel) return 0;
        const selection = body.selection orelse return 0;
        if (row != @max(selection.anchor.row, selection.end.row)) return 0;
        const height = COMMENT_BOX_HEIGHT * ctx.metrics.line / 20;
        // The card: 8 px from the sides and 6 px from the top and the bottom, 8 px inside.
        const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("diff_comment_box").flex_col().w(.{ .percent = 1 }).h(.{ .fixed = height })
            .px(.md).py(.toolbar_pad));
        defer box.end(ctx);
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("diff_comment_card").flex_col().size_full().p(.md).gap(.toolbar_pad)
            .bg(.surface).fill_override(tokens.popover_bg)
            .border_1().border_color(.border_focus).border_override(tokens.popover_border)
            .overlay_border().rounded(.card).popup_shadow());
        defer card.end(ctx);
        try body.draw_comment(ctx, card.id);
        return height;
    }

    /// The comment, then the keys and Cancel, Prompt and Add to prompt: right to left, the
    /// primary at the edge (reference: src/gui/app_diff_sel.odin:258-297).
    fn draw_comment(body: *Body, ctx: *Context, card_id: titan.Id) Error!void {
        var buffer: titan.Editor.TextBuffer = .{
            .bytes = &body.comment_bytes,
            .len = body.comment_len,
        };
        const wrap_w: ?f32 = if (ctx.box_of(card_id)) |c| blk: {
            const inner = c.width - @as(f32, @floatFromInt(
                2 * ctx.metrics.space(.md) +
                    2 * titan.element.box_padding(&ctx.metrics, .text_pad, .hairline) +
                    ctx.metrics.border(.thin),
            ));
            break :blk if (inner > 0) inner else null;
        } else null;
        _ = try titan.Editor.new(.none).value(&buffer)
            .tag("diff_comment")
            .placeholder("Add a comment…")
            .placeholder_focused(true)
            .lines(2)
            .height(.grow)
            .wrap_width(wrap_w)
            .focus(if (body.comment_focus) true else null)
            .show(ctx, @src());
        body.comment_focus = false;
        body.comment_len = buffer.len;
        const foot = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .tag("diff_comment_foot").flex_row().w(.grow).gap(.toolbar_pad).items_center()
            .child(div().w(.grow).overflow_x_hidden().pl(.xs)
            .child(elements.text(KEYS_HINT).text_role(.small).text_color(.faint_text)
            .whitespace_nowrap())));
        defer foot.end(ctx);
        if (try titan.Button.draw(ctx, @src(), CANCEL_LABEL, .{
            .tag = "diff_comment_cancel",
            .variant = .subtle,
            .size = .medium,
            .role = .small,
        })) {
            body.close_comment();
            ctx.refresh(@src());
            return;
        }
        const order: [2]Pick = if (body.comment_now) .{ .add, .send } else .{ .send, .add };
        for (order) |pick| {
            const send = pick == .send;
            const primary = send == body.comment_now;
            if (try titan.Button.draw(ctx, @src(), if (send) NOW_LABEL else ADD_LABEL, .{
                .key = .{ .number = @backingInt(pick) },
                .tag = if (send) "diff_comment_send" else "diff_comment_add",
                .variant = if (primary) .primary else .secondary,
                .size = .medium,
                .role = .small,
                .disabled = send and body.comment().len == 0,
            })) body.pick = pick;
        }
    }

    /// Ends the pointer area of each drawn line at `bottom`: the last line can be cut there, and
    /// the sideways bar is below it.
    pub fn cut_hits(body: *Body, bottom: f32) void {
        for (body.hits[0..body.count]) |*hit| {
            hit.height = @max(0, @min(hit.height, bottom - hit.y));
        }
    }

    /// Draws the round `+` line-selection marker centred on the gutter separator of the hovered
    /// diff row, and refreshes when hover moves across rows or over the badge
    /// (reference: src/gui/app_diff_sel.odin:118-174).
    pub fn draw_hover_plus(body: *Body, ctx: *Context, list: titan.Id, g: Geometry) Error!void {
        if (ctx.metrics.unit != .pixel) return;
        const dragging = if (body.selection) |s| s.dragging else false;
        var next_row: ?u32 = null;
        var next_plus = false;
        var plus_x: f32 = 0;
        var plus_y: f32 = 0;
        const scale = ctx.metrics.line / 20;
        const density = if (ctx.metrics.density > 0) ctx.metrics.density else 1;
        var sz: f32 = 0;
        if (!body.comment_open and !dragging) {
            if (ctx.target_of(list)) |target| {
                if (ctx.hovered(target)) {
                    const pointer = ctx.pointer_tracked(target.box);
                    const lx = pointer.x - target.box.x;
                    const ly = pointer.y - target.box.y;
                    const over_card = if (body.selection_card) |card|
                        card.contains(.{ .x = lx, .y = ly })
                    else
                        false;
                    if (!over_card) {
                        for (body.hits[0..body.count]) |hit| {
                            if (ly < hit.y or ly >= hit.y + hit.height) continue;
                            if (lx < hit.x or lx >= hit.x + hit.width) continue;
                            const gutter = hit.text_x - g.separator - g.text_pad;
                            // The painter rounds each edge to a physical pixel: the badge
                            // takes its center from the separator as painted.
                            const line_x = @round((target.box.x + gutter) * density);
                            const line_end = (target.box.x + gutter + g.separator) * density;
                            const line_w = @round(line_end) - line_x;
                            const side = @round((PLUS_DIAMETER * scale * density - line_w) / 2);
                            sz = (line_w + 2 * side) / density;
                            const px = (line_x - side) / density - target.box.x;
                            const badge_top = target.box.y + hit.y + (g.pitch - sz) / 2;
                            const py = @round(badge_top * density) / density - target.box.y;
                            // A cut line has no room for the button.
                            if (py >= 0 and py + sz <= hit.y + hit.height + 1) {
                                next_row = hit.row;
                                plus_x = px;
                                plus_y = py;
                                next_plus = lx >= px and lx < px + sz and ly >= py and ly < py + sz;
                            }
                            break;
                        }
                    }
                }
            }
        }
        if (next_row != body.hovered_row or next_plus != body.hovered_plus) {
            body.hovered_row = next_row;
            body.hovered_plus = next_plus;
            ctx.refresh(@src());
        }
        if (next_row == null) return;
        const z = ctx.layer.z() + 1;
        const circle_id = try ctx.make_id(@src(), .none);
        var circle = titan.element.box_declaration(ctx, .{
            .width = .{ .fixed = sz },
            .height = .{ .fixed = sz },
            .border = .thin,
            .border_color = .border_focus,
            .radius = .pill,
            .fill = .border,
            .tag = "diff_line_plus",
        });
        circle.floating = .{
            .offset = .{ .x = plus_x, .y = plus_y },
            .attach_to = .parent,
            .clip_to = .attached_parent,
            .pointer_capture_mode = .passthrough,
            .z_index = z,
        };
        const tag = try ctx.add_tag(circle_id, "diff_line_plus");
        try ctx.open(circle_id, circle, .{
            .color = .border,
            .border_color = .border_focus,
            .border = .thin,
            .radius = .pill,
            .tag = tag,
        });
        ctx.close();
        // Equal insets of whole physical pixels: an arm cannot fall half a pixel off the center.
        const across = @min(
            @round((sz - PLUS_ARM_THICKNESS * scale) * density / 2),
            @floor((sz * density - 1) / 2),
        ) / density;
        const along = @round((sz - PLUS_ARM_LENGTH * scale) * density / 2) / density;
        const t = sz - 2 * across;
        const l = sz - 2 * along;
        const cross_color: Color = if (next_plus) .strong else .text;
        const x0 = plus_x + along;
        const y0 = plus_y + along;
        const m0 = plus_x + across;
        const n0 = plus_y + across;
        try draw_plus_bar(ctx, @src(), 0, x0, n0, l, t, cross_color, z + 1);
        try draw_plus_bar(ctx, @src(), 1, m0, y0, t, l, cross_color, z + 1);
    }

    fn draw_plus_bar(
        ctx: *Context,
        src: std.lang.SourceLocation,
        key: u32,
        x: f32,
        y: f32,
        width: f32,
        height: f32,
        fill: Color,
        z_index: i16,
    ) Error!void {
        const id = try ctx.make_id(src, .{ .number = key });
        var decl = titan.element.box_declaration(ctx, .{
            .width = .{ .fixed = width },
            .height = .{ .fixed = height },
            .fill = fill,
        });
        decl.floating = .{
            .offset = .{ .x = x, .y = y },
            .attach_to = .parent,
            .clip_to = .attached_parent,
            .pointer_capture_mode = .passthrough,
            .z_index = z_index,
        };
        try ctx.open(id, decl, .{ .color = fill });
        ctx.close();
    }

    pub fn draw_line(
        body: *Body,
        store: *const patch.Store,
        ctx: *Context,
        g: Geometry,
        file: u32,
        i: u32,
        y: f32,
        opts: LineOptions,
    ) Error!f32 {
        const row = store.row(i);
        const gutter = g.gutter(store.section(file).digits);
        if (row.kind == .gap and ctx.metrics.unit == .pixel) {
            if (row.gap > 0) {
                try draw_gap_count(ctx, g, gutter, i, row.gap);
            } else {
                try draw_gap(ctx, g.pitch, i);
            }
            return g.pitch;
        }
        const pixels = ctx.metrics.unit == .pixel;
        const neutral: Color = if (pixels) .faint_text else .faint;
        const fill: Color, const ink: Color = switch (row.kind) {
            .added => .{ .diff_add, .success },
            .removed => .{ .diff_remove, .danger },
            .context, .note => .{ .none, neutral },
            .gap => .{ if (ctx.metrics.unit == .pixel) .code else .raised, .faint },
        };
        const line = store.text(i);
        const spans = store.spans(i);
        const wrap_cols: u32 = if (row.kind == .gap) 0 else opts.wrap_cols;
        const total_visual: u32 = if (wrap_cols > 0) visual_lines(line, wrap_cols) else 1;
        const avail_visual: u32 = total_visual -| opts.first_visual;
        const content_visual: u32 = if (opts.max_visual > 0)
            @min(avail_visual, opts.max_visual)
        else
            avail_visual;
        const drawn_visual: u32 = @max(1, @max(content_visual, opts.pad_to_visual));
        const total_height = @as(f32, @floatFromInt(drawn_visual)) * g.pitch;

        const source = store.original(i);
        const selected = if (body.selection) |s|
            if (s.side == opts.side and s.side.includes(row.kind))
                s.range(i, @intCast(source.len))
            else
                null
        else
            null;
        const line_selected = selected != null and body.selection.?.lines;
        const marked = body.revealed_row == i or line_selected;
        const height: titan.element.Sizing = .{ .fixed = total_height };
        const width_sizing: titan.element.Sizing = if (opts.width) |w|
            .{ .fixed = w }
        else
            .{ .percent = 1 };
        var tag_buf: [28]u8 = undefined;
        const tag = if (!opts.split_side_id)
            std.mem.print(&tag_buf, "diff_line_{d}", .{i}) catch unreachable
        else if (opts.side == .old)
            std.mem.print(&tag_buf, "diff_line_l_{d}", .{i}) catch unreachable
        else
            std.mem.print(&tag_buf, "diff_line_r_{d}", .{i}) catch unreachable;
        const theme = &ctx.options.theme;
        const row_fill: Color = if (marked) .selection else fill;
        const row_tint: ?Rgba = if (line_selected and pixels) theme.diff_selection_bg else null;
        // A row is no clip container (the list clips): Levi keeps at most 100 clip containers,
        // also those of the last frame, and a far jump gives each row a new id. The reference
        // clips only scrolled text (src/gui/app_diff.odin:1093).
        // The fill is a light tint and the bar the solid ink: the syntax colors stay readable
        // (docs/lessons/decision/gui-diff-colors-light-red-green-tint-solid-sign-bar-syntax-c.md).
        const skip: u32 = if (wrap_cols == 0 and !(row.kind == .gap and row.gap > 0))
            titan.text_wrap.cut_start(ctx.measure.?, .mono, line, opts.shift)
        else
            0;
        const cache_id = try ctx.make_id(@src(), .{
            .number = (@as(u64, file) << 36) | (@as(u64, @backingInt(opts.side)) << 32) | i,
        });
        var hasher = std.hash.Wyhash.init(0x4449_4646_4c49_4e45);
        hasher.update(line);
        hasher.update(std.mem.sliceAsBytes(spans));
        hasher.update(std.mem.asBytes(&row.kind));
        hasher.update(std.mem.asBytes(&row.number));
        hasher.update(std.mem.asBytes(&row.gap));
        hasher.update(std.mem.asBytes(&wrap_cols));
        hasher.update(std.mem.asBytes(&opts.first_visual));
        hasher.update(std.mem.asBytes(&opts.max_visual));
        hasher.update(std.mem.asBytes(&opts.pad_to_visual));
        hasher.update(std.mem.asBytes(&opts.shift));
        hasher.update(std.mem.asBytes(&opts.clip_cols));
        hasher.update(std.mem.asBytes(&opts.split_side_id));
        hasher.update(std.mem.asBytes(&opts.side));
        hasher.update(std.mem.asBytes(&marked));
        hasher.update(std.mem.asBytes(&line_selected));
        const has_selected = selected != null;
        hasher.update(std.mem.asBytes(&has_selected));
        if (selected) |range| hasher.update(std.mem.asBytes(&range));
        hasher.update(std.mem.asBytes(&gutter));
        hasher.update(std.mem.asBytes(&total_height));
        hasher.update(std.mem.asBytes(&g));
        const has_width = opts.width != null;
        hasher.update(std.mem.asBytes(&has_width));
        if (opts.width) |w| hasher.update(std.mem.asBytes(&w));
        hasher.update(std.mem.asBytes(&opts.marks.hits.len));
        if (opts.marks.hits.len > 0) {
            hasher.update(std.mem.sliceAsBytes(opts.marks.hits));
        }
        const has_current = opts.marks.current != null;
        hasher.update(std.mem.asBytes(&has_current));
        if (opts.marks.current) |cur| hasher.update(std.mem.asBytes(&cur));
        const DrawArgs = struct {
            tag: []const u8,
            width_sizing: titan.element.Sizing,
            height: titan.element.Sizing,
            row_fill: Color,
            row_tint: ?Rgba,
            marked: bool,
            row: patch.Row,
            ink: Color,
            g: Geometry,
            gutter: f32,
            total_height: f32,
            opts: LineOptions,
            line: []const u8,
            spans: []const patch.Span,
            source: []const u8,
            selected: ?[2]u32,
            wrap_cols: u32,
            content_visual: u32,
            skip: u32,
        };
        const DrawHelper = struct {
            fn run(c: *Context, a: DrawArgs) Error!void {
                const th = &c.options.theme;
                var tree = elements.open(c);
                defer tree.close();
                var line_box = div().id(a.tag).tag(a.tag).flex_row().w(a.width_sizing).h(a.height)
                    .bg(a.row_fill);
                if (a.row_tint) |tint| line_box = line_box.fill_override(tint);
                var line_row = try tree.begin(c, line_box);
                const bar: Color = if (a.marked) .accent else switch (a.row.kind) {
                    .added, .removed => a.ink,
                    else => .none,
                };
                const pixel_bar = @min(a.g.bar, 2 * c.metrics.line / 20);
                const solid = if (c.metrics.unit == .pixel) pixel_bar else a.g.bar;
                const tokens = titan.themes.tokens_of(th);
                const theme_ink = if (a.marked)
                    (if (c.metrics.unit == .pixel) tokens.diff_sel_bar else null)
                else
                    diff_ink(th, a.row.kind);
                try line_row.lower(c, stripe(solid, a.total_height, bar, theme_ink));
                try line_row.lower(c, stripe(a.g.bar - solid, a.total_height, .none, null));
                const number = try line_row.begin(c, div().at(@src()).flex_row()
                    .w(.{ .fixed = a.gutter - a.g.bar - a.g.number_pad })
                    .justify_end().h(a.height));
                if (a.row.number > 0 and a.opts.first_visual == 0) {
                    var buf: [10]u8 = undefined;
                    const n = std.mem.print(&buf, "{d}", .{a.row.number}) catch unreachable;
                    const context_number = a.row.kind == .context and c.metrics.unit == .pixel;
                    _ = try titan.label(c, @src(), n, .{
                        .role = .mono,
                        .color = a.ink,
                        .ink_override = if (context_number)
                            th.diff_line_number
                        else
                            diff_ink(th, a.row.kind),
                        .wrap = .none,
                    });
                }
                number.end(c);
                try line_row.lower(c, stripe(a.g.number_pad, a.total_height, .none, null));
                try line_row.lower(c, stripe(a.g.separator, a.total_height, .border, null));
                try line_row.lower(c, stripe(a.g.text_pad, a.total_height, .none, null));

                const sel_disp: ?[2]u32 = if (a.selected) |range| .{
                    sel.display_byte(a.source, range[0]),
                    sel.display_byte(a.source, range[1]),
                } else null;
                if (a.row.kind == .gap and a.row.gap > 0) {
                    var buffer: [32]u8 = undefined;
                    const label = std.mem.print(&buffer, "{d} unmodified lines", .{a.row.gap}) catch
                        unreachable;
                    _ = try titan.label(c, @src(), label, .{ .role = .small, .color = .faint });
                } else if (a.wrap_cols == 0) {
                    const seg_end: u32 = if (a.opts.clip_cols > 0)
                        advance_columns(a.line, a.skip, a.opts.clip_cols)
                    else
                        @intCast(a.line.len);
                    try draw_code_segment(
                        c,
                        a.line,
                        a.skip,
                        seg_end,
                        0,
                        a.spans,
                        sel_disp,
                        a.marked,
                        a.opts.marks,
                    );
                } else if (a.content_visual > 0) {
                    var code_col = try line_row.begin(
                        c,
                        div().at(@src()).flex_col().w(.grow).h(a.height),
                    );
                    var seg_start: u32 = 0;
                    for (0..a.opts.first_visual) |_| {
                        if (seg_start >= a.line.len) break;
                        seg_start = next_wrap_end(a.line, seg_start, a.wrap_cols);
                    }
                    for (0..a.content_visual) |sub_idx| {
                        const sub: u32 = @intCast(sub_idx);
                        const seg_end = if (seg_start < a.line.len)
                            next_wrap_end(a.line, seg_start, a.wrap_cols)
                        else
                            seg_start;
                        const vrow = try code_col.begin(c, div().key(a.opts.first_visual + sub)
                            .flex_row().w(.{ .percent = 1 }).h(.{ .fixed = a.g.pitch }));
                        try draw_code_segment(
                            c,
                            a.line,
                            seg_start,
                            seg_end,
                            0,
                            a.spans,
                            sel_disp,
                            a.marked,
                            a.opts.marks,
                        );
                        vrow.end(c);
                        seg_start = seg_end;
                    }
                    code_col.end(c);
                }
                line_row.end(c);
            }
        };

        try titan.cached(ctx, .{
            .id = cache_id,
            .version = hasher.final(),
            .constraints = .{
                // A line without its own width fills the list: a resize of the pane must miss.
                .avail_width = if (opts.width orelse opts.list_width) |w|
                    .{ .definite = w }
                else
                    .max_content,
                .avail_height = .{ .definite = total_height },
            },
        }, DrawHelper.run, .{DrawArgs{
            .tag = tag,
            .width_sizing = width_sizing,
            .height = height,
            .row_fill = row_fill,
            .row_tint = row_tint,
            .marked = marked,
            .row = row,
            .ink = ink,
            .g = g,
            .gutter = gutter,
            .total_height = total_height,
            .opts = opts,
            .line = line,
            .spans = spans,
            .source = source,
            .selected = selected,
            .wrap_cols = wrap_cols,
            .content_visual = content_visual,
            .skip = skip,
        }});
        if (body.count < VISIBLE_MAX and row.kind != .gap and row.kind != .note) {
            body.hits[body.count] = .{
                .row = i,
                .file = file,
                .y = y,
                .height = total_height,
                .x = opts.x,
                .width = opts.width orelse std.math.inf(f32),
                .text_x = opts.x + gutter + g.separator + g.text_pad,
                .skip_x = if (skip == 0) 0 else ctx.text_advance(.mono, line[0..skip]),
                .wrap_cols = wrap_cols,
                .first_visual = opts.first_visual,
                .side = opts.side,
            };
            body.count += 1;
        }
        return total_height;
    }

    /// Draws one plain source file row with the same gutter, separator, selection tint and find
    /// highlights as the diff body (reference: src/gui/app_files.odin:651-717, app_diff.odin:1049).
    pub fn draw_file_line(
        body: *Body,
        ctx: *Context,
        g: Geometry,
        row: u32,
        digits: u8,
        raw_line: []const u8,
        line_offset: u32,
        spans: []const patch.Span,
        y: f32,
        marks: Marks,
        shift: f32,
        active: bool,
        pulse_percent: u8,
    ) Error!void {
        const gutter = g.gutter(digits);
        const pixels = ctx.metrics.unit == .pixel;
        const selected = if (body.selection) |s|
            if (!s.is_empty()) s.range(row, @intCast(raw_line.len)) else null
        else
            null;
        const line_selected = selected != null and body.selection.?.lines;
        const height: titan.element.Sizing = .{ .fixed = g.pitch };
        var tag_buf: [24]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "file_line_{d}", .{row}) catch unreachable;
        const theme = &ctx.options.theme;
        const row_fill: Color = if (line_selected)
            .selection
        else if (active)
            .line_active_bg
        else
            .none;
        const row_tint: ?Rgba = if (line_selected and pixels)
            theme.diff_selection_bg
        else if (pulse_percent > 0)
            titan.themes.mix(theme.rgba(.code), theme.rgba(.accent), pulse_percent)
        else
            null;
        var tree = elements.open(ctx);
        defer tree.close();
        var line_box = div().id(tag).tag(tag).flex_row().w(.{ .percent = 1 }).h(height)
            .bg(row_fill);
        if (row_tint) |tint| line_box = line_box.fill_override(tint);
        var line_row = try tree.begin(ctx, line_box);
        const bar: Color = if (line_selected) .accent else .none;
        const pixel_bar = @min(g.bar, 2 * ctx.metrics.line / 20);
        const solid = if (pixels) pixel_bar else g.bar;
        try line_row.lower(ctx, stripe(solid, g.pitch, bar, null));
        try line_row.lower(ctx, stripe(g.bar - solid, g.pitch, .none, null));
        const number = try line_row.begin(ctx, div().at(@src()).flex_row()
            .w(.{ .fixed = gutter - g.bar - g.number_pad }).justify_end().h(height));
        var num_buf: [10]u8 = undefined;
        const n = std.mem.print(&num_buf, "{d}", .{row + 1}) catch unreachable;
        _ = try titan.label(ctx, @src(), n, .{
            .role = .mono,
            .color = if (active) .line_number_active else .line_number,
            .wrap = .none,
        });
        number.end(ctx);
        try line_row.lower(ctx, stripe(g.number_pad, g.pitch, .none, null));
        try line_row.lower(ctx, stripe(g.separator, g.pitch, .border, null));
        try line_row.lower(ctx, stripe(g.text_pad, g.pitch, .none, null));
        var tab_buf: [FILE_LINE_BYTES_MAX]u8 = undefined;
        var tab_spans: [FILE_LINE_SPANS_MAX]patch.Span = undefined;
        const has_tabs = std.mem.findScalar(u8, raw_line, '\t') != null;
        const expanded = if (has_tabs)
            expand_file_tabs(raw_line, line_offset, spans, &tab_buf, &tab_spans)
        else
            ExpandedLine{ .text = raw_line, .spans = spans, .base = line_offset };
        const skip = titan.text_wrap.cut_start(ctx.measure.?, .mono, expanded.text, shift);
        if (selected) |range| {
            const lo = @min(
                expanded.text.len,
                @max(skip, sel.display_byte(raw_line, range[0])),
            );
            const hi = @min(
                expanded.text.len,
                @max(lo, sel.display_byte(raw_line, range[1])),
            );
            try code(ctx, expanded.text[skip..lo], expanded.base + skip, expanded.spans, .none);
            try code(
                ctx,
                expanded.text[lo..hi],
                expanded.base + lo,
                expanded.spans,
                if (line_selected) .none else .text_selection,
            );
            try code(ctx, expanded.text[hi..], expanded.base + hi, expanded.spans, .none);
        } else try marked_code_at(ctx, expanded.text, skip, expanded.base, expanded.spans, marks);
        line_row.end(ctx);
        if (body.count < VISIBLE_MAX) {
            body.hits[body.count] = .{
                .row = row,
                .file = 0,
                .y = y,
                .height = g.pitch,
                .text_x = gutter + g.separator + g.text_pad,
                .skip_x = if (skip == 0) 0 else ctx.text_advance(.mono, expanded.text[0..skip]),
            };
            body.count += 1;
        }
    }
};

const FILE_LINE_BYTES_MAX = 4096;
const FILE_LINE_SPANS_MAX = 256;

const ExpandedLine = struct {
    text: []const u8,
    spans: []const patch.Span,
    base: u32,
};

fn expand_file_tabs(
    raw: []const u8,
    line_offset: u32,
    spans: []const patch.Span,
    out_bytes: *[FILE_LINE_BYTES_MAX]u8,
    out_spans: *[FILE_LINE_SPANS_MAX]patch.Span,
) ExpandedLine {
    var used: u32 = 0;
    var span_count: u32 = 0;
    var active = false;
    var cursor = std.sort.partitionPoint(patch.Span, spans, line_offset, span_ends_before);
    for (raw, 0..) |c, j| {
        const pos = line_offset + @as(u32, @intCast(j));
        while (cursor < spans.len and spans[cursor].start + spans[cursor].len <= pos) {
            cursor += 1;
            active = false;
        }
        const width: u32 = if (c == '\t') 4 else 1;
        if (used + width > out_bytes.len) break;
        const start_col = used;
        for (0..width) |_| {
            out_bytes[used] = if (c == '\t') ' ' else c;
            used += 1;
        }
        if (cursor < spans.len and spans[cursor].start <= pos) {
            if (!active) {
                if (span_count < out_spans.len) {
                    out_spans[span_count] = .{
                        .start = start_col,
                        .len = width,
                        .role = spans[cursor].role,
                    };
                    span_count += 1;
                    active = true;
                }
            } else {
                out_spans[span_count - 1].len += width;
            }
        }
    }
    return .{
        .text = out_bytes[0..used],
        .spans = out_spans[0..span_count],
        .base = 0,
    };
}

fn span_ends_before(offset: u32, span: patch.Span) bool {
    return span.start + span.len <= offset;
}

/// The theme's own ink of an added or removed row: its bar and its line number.
fn diff_ink(theme: *const titan.command.Theme, kind: patch.RowKind) ?Rgba {
    return switch (kind) {
        .added => theme.diff_add_ink,
        .removed => theme.diff_remove_ink,
        .context, .note, .gap => null,
    };
}

/// "N unmodified lines" on the code fill at the code column, with no gutter marks
/// (reference: src/gui/app_diff.odin:1057, 1066-1073).
fn draw_gap_count(ctx: *Context, g: Geometry, gutter: f32, index: u32, gap: u32) Error!void {
    var tag_buffer: [24]u8 = undefined;
    const tag = std.mem.print(&tag_buffer, "diff_line_{d}", .{index}) catch unreachable;
    var buffer: [32]u8 = undefined;
    const label = std.mem.print(&buffer, "{d} unmodified lines", .{gap}) catch unreachable;
    const lead = gutter + g.separator + g.text_pad;
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().id(tag).tag(tag).flex_row().w(.{ .percent = 1 })
        .h(.{ .fixed = g.pitch }).bg(.code).items_center()
        .child(if (lead == 0) .none else div().w(.{ .fixed = lead }).h(.{ .fixed = g.pitch }))
        .child(elements.text(label).text_role(.small).text_color(.faint_text)
        .whitespace_nowrap()));
}

fn draw_gap(ctx: *Context, pitch: f32, index: u32) Error!void {
    var tag_buffer: [24]u8 = undefined;
    const tag = std.mem.print(&tag_buffer, "diff_line_{d}", .{index}) catch unreachable;
    var tree = elements.open(ctx);
    defer tree.close();
    const dots = elements.text("⋯").text_role(.small).text_color(.faint_text).whitespace_nowrap();
    try tree.lower(ctx, div().id(tag).tag(tag).flex_col().w(.{ .percent = 1 })
        .h(.{ .fixed = pitch }).bg(.code)
        .child(div().flex_row().size_full().justify_center().items_center().child(dots))
        .child(titan.components.Rule.h(@floatFromInt(ctx.metrics.border(.thin)))));
}

const Rgba = titan.command.Rgba;

fn code(
    ctx: *Context,
    bytes: []const u8,
    at: u32,
    spans: []const patch.Span,
    fill: Color,
) Error!void {
    if (bytes.len == 0) return;
    const row = try elements.open(ctx).begin_and_close(ctx, div().key(at).flex_row().bg(fill));
    try timeline_view.draw_code(.{}, ctx, bytes, 0, at, spans, .text);
    row.end(ctx);
}

fn draw_code_segment(
    ctx: *Context,
    line: []const u8,
    seg_start: u32,
    seg_end: u32,
    base_offset: u32,
    spans: []const patch.Span,
    sel_disp: ?[2]u32,
    marked: bool,
    marks: Marks,
) Error!void {
    if (seg_end <= seg_start) return;
    if (sel_disp) |range| {
        const lo = std.math.clamp(range[0], seg_start, seg_end);
        const hi = std.math.clamp(range[1], lo, seg_end);
        try code(ctx, line[seg_start..lo], base_offset + seg_start, spans, .none);
        try code(
            ctx,
            line[lo..hi],
            base_offset + lo,
            spans,
            if (marked) .none else .text_selection,
        );
        try code(ctx, line[hi..seg_end], base_offset + hi, spans, .none);
        return;
    }
    try marked_code_slice(ctx, line, seg_start, seg_end, base_offset, spans, marks);
}

/// The row's code with the find hits tinted; in pixel mode uses the find highlight hue with
/// alpha 110 + 1px border (alpha 220) for the current hit and alpha 45 for other hits.
/// reference: src/gui/app_diff_find.odin:89-113 (find_row)
fn marked_code_at(
    ctx: *Context,
    line: []const u8,
    from: u32,
    base_offset: u32,
    spans: []const patch.Span,
    marks: Marks,
) Error!void {
    return marked_code_slice(ctx, line, from, @intCast(line.len), base_offset, spans, marks);
}

fn marked_code_slice(
    ctx: *Context,
    line: []const u8,
    from: u32,
    to: u32,
    base_offset: u32,
    spans: []const patch.Span,
    marks: Marks,
) Error!void {
    var at: u32 = from;
    const pixels = ctx.metrics.unit == .pixel;
    for (marks.hits, 0..) |hit, n| {
        const start = @max(from, @min(hit.start, to));
        const end = @min(hit.end, to);
        if (start < at or end <= start) continue;
        try code(ctx, line[at..start], base_offset + at, spans, .none);
        const current = if (marks.current) |c| c == n else false;
        if (pixels) {
            const base = ctx.options.theme.rgba(.warning);
            const fill: Rgba = .{
                .r = base.r,
                .g = base.g,
                .b = base.b,
                .a = if (current) 110 else 45,
            };
            const border: ?Rgba = if (current)
                .{ .r = base.r, .g = base.g, .b = base.b, .a = 220 }
            else
                null;
            const mark = try elements.open(ctx).begin_and_close(ctx, div().key(start).flex_row()
                .bg(if (current) .text_selection else .selection).fill_override(fill)
                .border(if (current) .thin else .none).border_rgba(border).rounded(.inner));
            try timeline_view.draw_code(
                .{},
                ctx,
                line[start..end],
                0,
                base_offset + start,
                spans,
                .text,
            );
            mark.end(ctx);
        } else {
            const tint: titan.command.ColorToken = if (current) .text_selection else .selection;
            try code(ctx, line[start..end], base_offset + start, spans, tint);
        }
        at = end;
    }
    try code(ctx, line[at..to], base_offset + at, spans, .none);
}

fn new_selection(
    file: u32,
    point: sel.Position,
    lines_pick: bool,
    side: Side,
) sel.Selection {
    return .{
        .file = file,
        .anchor = point,
        .end = point,
        .lines = lines_pick,
        .dragging = true,
        .side = side,
    };
}

/// A strip of the row `w` wide: a gutter part, the separator or a pad.
fn stripe(w: f32, h: f32, fill: Color, tint: ?Rgba) elements.Element {
    if (w == 0) return .none;
    const strip = div().w(.{ .fixed = w }).h(.{ .fixed = h }).bg(fill);
    return if (tint) |ink| strip.fill_override(ink) else strip;
}
// no reference test: user decision (lesson 164) docs/lessons/decisions/
// targino-syntax-and-line-number-colours-come-from-targino-nvi.md (targino.nvim init.lua:77)
test "diff body: Targino selection uses Visual bg #2d1524; other themes keep theirs" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const diff_text =
        "diff --git a/init.lua b/init.lua\n" ++
        "--- a/init.lua\n" ++
        "+++ b/init.lua\n" ++
        "@@ -1,1 +1,1 @@\n" ++
        " local x = 1\n";
    const kw_at = std.mem.find(u8, diff_text, "local").?;
    const files = [_]patch.FileInput{.{
        .path = "init.lua",
        .patch = diff_text,
        .spans = &.{.{ .start = @intCast(kw_at), .len = 5, .role = .keyword }},
    }};
    var store: patch.Store = .{};
    defer store.deinit(gpa);
    try store.load(gpa, &files);

    const Screen = struct {
        body: *Body,
        store: *const patch.Store,
        pub fn run(self: *@This(), c: *Context) Error!void {
            const g = Geometry.of(c, @import("../../layouts/shell/spacing.zig").CODE_FONT_DEFAULT);
            _ = try self.body.draw_line(self.store, c, g, 0, 0, 0, .{});
        }
    };

    const visual_bg = comptime titan.themes.hex("#2d1524");
    const kw_fg = comptime titan.themes.hex("#a1495c");

    // 1) Targino line selection and character selection: Visual bg #2d1524, syntax fg unchanged.
    for ([_]bool{ true, false }) |lines_mode| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 200 }, 1));
        defer t.deinit();
        var body: Body = .{
            .selection = .{
                .file = 0,
                .anchor = .{ .row = 0, .byte = 0 },
                .end = .{ .row = 0, .byte = 5 },
                .lines = lines_mode,
                .dragging = false,
            },
        };
        var screen: Screen = .{ .body = &body, .store = &store };
        _ = try t.settle(ctx, &screen);
        const frame = try titan.renderer.run_frame(ctx, &t, &screen);
        var found_bg = false;
        var found_kw = false;
        for (frame.commands) |cmd| {
            switch (cmd.kind) {
                .rectangle => |rect| {
                    if (std.meta.eql(visual_bg, rect.color)) found_bg = true;
                },
                .text => |t_cmd| {
                    const bytes = frame.text[t_cmd.text.start..][0..t_cmd.text.len];
                    if (std.mem.eql(u8, bytes, "local")) {
                        found_kw = true;
                        try testing.expectEqual(kw_fg, t_cmd.color);
                    }
                },
                else => {},
            }
        }
        try testing.expect(found_bg);
        try testing.expect(found_kw);
    }

    // 2) Another theme (Nord) keeps its own selection fill.
    {
        const ctx = try Context.create(gpa, .{ .theme = titan.themes.theme(.nord) });
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 200 }, 1));
        defer t.deinit();
        var body: Body = .{
            .selection = .{
                .file = 0,
                .anchor = .{ .row = 0, .byte = 0 },
                .end = .{ .row = 0, .byte = 5 },
                .lines = true,
                .dragging = false,
            },
        };
        var screen: Screen = .{ .body = &body, .store = &store };
        _ = try t.settle(ctx, &screen);
        const frame = try titan.renderer.run_frame(ctx, &t, &screen);
        const tn_sel = ctx.options.theme.rgba(.selection);
        var found_tn_sel = false;
        for (frame.commands) |cmd| {
            switch (cmd.kind) {
                .rectangle => |rect| {
                    if (std.meta.eql(tn_sel, rect.color)) found_tn_sel = true;
                    try testing.expect(!std.meta.eql(visual_bg, rect.color));
                },
                else => {},
            }
        }
        try testing.expect(found_tn_sel);
    }
}

test "selection: diff press below last line, small move click, and double-click word drag" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const diff_text =
        "diff --git a/init.lua b/init.lua\n" ++
        "--- a/init.lua\n" ++
        "+++ a/init.lua\n" ++
        "@@ -1,2 +1,2 @@\n" ++
        " alpha beta gamma\n" ++
        " delta epsilon\n";
    const files = [_]patch.FileInput{.{ .path = "init.lua", .patch = diff_text, .spans = &.{} }};
    var store: patch.Store = .{};
    defer store.deinit(gpa);
    try store.load(gpa, &files);

    const Screen = struct {
        body: *Body,
        store: *const patch.Store,
        g: Geometry = undefined,
        pub fn run(self: *@This(), c: *Context) Error!void {
            const g = Geometry.of(c, @import("../../layouts/shell/spacing.zig").CODE_FONT_DEFAULT);
            self.g = g;
            const list_id = try c.make_id(@src(), .none);
            const open = elements.open(c);
            const tree = try open.begin_and_close(c, div().with_id(list_id).flex_col().size_full());
            self.body.input(c, list_id, self.store, g, null);
            self.body.count = 0;
            _ = try self.body.draw_line(self.store, c, g, 0, 0, 0, .{});
            _ = try self.body.draw_line(self.store, c, g, 0, 1, g.pitch, .{});
            tree.end(c);
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 200 }, 1));
    defer t.deinit();
    var body: Body = .{};
    var screen: Screen = .{ .body = &body, .store = &store };
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    const g = screen.g;
    const text_x = body.hits[0].text_x;

    // 1) Press below the last line maps to the end of the last line.
    const below: titan.event.Point = .{ .x = text_x + 4, .y = g.pitch * 4 };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = below } });
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(body.selection != null);
    try testing.expectEqual(@as(u32, 1), body.selection.?.anchor.row);
    try testing.expectEqual(@as(u32, "delta epsilon".len), body.selection.?.anchor.byte);
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = below } });
    _ = try titan.renderer.run_frame(ctx, &t, &screen);

    // 2) Small pointer move under 3 logical px stays a click (empty selection).
    const mid = text_x + g.advance * 2.5;
    const press: titan.event.Point = .{ .x = mid - 0.8, .y = g.pitch * 0.5 };
    const nudge: titan.event.Point = .{ .x = mid + 1.2, .y = g.pitch * 0.5 };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = press } });
    try t.push(.{ .motion = .{ .position = nudge, .button = .left } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = nudge } });
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(body.selection == null or body.selection.?.is_empty());

    // 3) Double-click press + drag extends by whole words ("alpha beta").
    const on_alpha: titan.event.Point = .{ .x = text_x + g.advance * 2, .y = g.pitch * 0.5 };
    const on_beta: titan.event.Point = .{ .x = text_x + g.advance * 8, .y = g.pitch * 0.5 };
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = on_alpha,
        .clicks = 2,
    } });
    try t.push(.{ .motion = .{ .position = on_beta, .button = .left } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = on_beta } });
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    const s = body.selection orelse return error.MissingDiffSelection;
    try testing.expectEqual(@as(u32, 0), s.anchor.byte);
    try testing.expectEqual(@as(u32, "alpha beta".len), s.end.byte);
}
