//! Layout and input for the rows between file headers. Keep hit boxes for the visible window
//! only. A large patch must not allocate one layout element for each source line.
const std = @import("std");
const ymui = @import("ymui");
const patch = @import("diff_patch.zig");
const sel = @import("diff_selection.zig");
const timeline_view = @import("timeline_view.zig");
const Marks = @import("diff_find.zig").Marks;

const Error = ymui.context.Error;
const Color = ymui.command.ColorToken;
const Context = ymui.Context;
const VISIBLE_MAX = 256;
const COMMENT_BYTES_MAX = 4096;
const ADD_LABEL = "Add to prompt";
const NOW_LABEL = "Prompt";
const CANCEL_LABEL = "Cancel";
const KEYS_HINT = "⌘Enter";
/// Logical height of the comment box under the selected lines, with its margins
/// (reference: src/gui/app_diff_sel.odin:63, SEL_BOX_H).
const COMMENT_BOX_HEIGHT: f32 = 128;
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
            if (code_font == @import("spacing.zig").CODE_FONT_DEFAULT) {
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

const Hit = struct {
    row: u32,
    file: u32,
    y: f32,
    text_x: f32,
};

pub const Body = struct {
    revealed_row: ?u32 = null,
    hits: [VISIBLE_MAX]Hit = undefined,
    count: u16 = 0,
    selection: ?sel.Selection = null,
    selection_card: ?ymui.metrics.Rect = null,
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
    first: u32 = 0,
    wheel_remainder: f32 = 0,

    pub fn input(
        body: *Body,
        ctx: *Context,
        id: ymui.Id,
        store: *const patch.Store,
        g: Geometry,
    ) void {
        const target = ctx.target_of(id) orelse return;
        if (body.comment_open) return;
        for (ctx.frame_events()) |*event| {
            if (ctx.match(event, target, @src()) != .yes) continue;
            const position = switch (event.data) {
                .wheel => |wheel| {
                    const rows = ymui.scroll.wheel_rows(&body.wheel_remainder, wheel.delta.y);
                    const next = @as(i64, body.first) + rows;
                    body.first = @intCast(std.math.clamp(next, 0, std.math.maxInt(u32)));
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                    continue;
                },
                .mouse => |mouse| if (mouse.button == .left) mouse.position else continue,
                .motion => |motion| if (motion.button == .left) motion.position else continue,
                else => continue,
            };
            const y = position.y - target.box.y;
            for (body.hits[0..body.count]) |hit| {
                if (y < hit.y or y >= hit.y + g.pitch) continue;
                const x = position.x - target.box.x - hit.text_x;
                const col: u32 = @intFromFloat(@round(@max(0, x) / g.advance));
                const source = store.original(hit.row);
                const pos: sel.Position = .{ .row = hit.row, .byte = sel.byte_at(source, col) };
                if (event.data == .mouse and event.data.mouse.action == .press) {
                    const mouse = event.data.mouse;
                    if (mouse.mods.shift and body.selection != null and
                        body.selection.?.file == hit.file)
                    {
                        body.selection.?.end = pos;
                    } else if (body.selection) |s| {
                        const same_line = s.anchor.row == hit.row and s.end.row == hit.row;
                        if (x < 0 and s.lines and same_line) {
                            body.clear_selection();
                        } else {
                            body.selection = new_selection(hit.file, pos, x, mouse.clicks);
                        }
                    } else {
                        body.selection = new_selection(hit.file, pos, x, mouse.clicks);
                    }
                    if (body.selection) |*s| {
                        if (mouse.clicks == 2 and x >= 0) {
                            const bounds = sel.word(source, pos.byte);
                            s.anchor.byte = bounds[0];
                            s.end.byte = bounds[1];
                        }
                        // A triple click on code selects the line's text, not a line pick
                        // (src/gui/app_diff_text.odin:145-149).
                        if (mouse.clicks >= 3 and x >= 0) {
                            s.anchor.byte = 0;
                            s.end.byte = @intCast(source.len);
                        }
                        ctx.capture_set(id);
                    }
                    ctx.handle(event, @src());
                    ctx.refresh(@src());
                    break;
                } else if (body.selection) |*s| {
                    if (!s.dragging or s.file != hit.file) break;
                    s.end = pos;
                } else break;
                ctx.handle(event, @src());
                ctx.refresh(@src());
                break;
            }
            if (event.data == .mouse and event.data.mouse.action == .release) {
                if (body.selection) |*s| s.dragging = false;
                ctx.capture_release(id);
                ctx.refresh(@src());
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
    pub fn draw_selection(body: *Body, ctx: *Context, list: ymui.Id, g: Geometry) Error!void {
        body.selection_card = null;
        body.pick = .none;
        const selection = body.selection orelse return;
        if (!selection.lines or ctx.metrics.unit != .pixel) return;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.action != .press) continue;
            if (key.code == .escape and key.mods.is_none()) {
                if (body.comment_open) body.close_comment() else body.clear_selection();
                ctx.handle(event, @src());
                ctx.refresh(@src());
                return;
            }
            if (body.comment_open and key.code == .enter and key.mods.is_command()) {
                ctx.handle(event, @src());
                // The primary button's action; Prompt needs a comment
                // (reference: src/gui/app_diff_sel.odin:296-297).
                if (!body.comment_now) {
                    body.pick = .add;
                } else if (body.comment().len > 0) body.pick = .send;
            }
        }
        if (selection.dragging or body.comment_open) return;
        const box = ctx.box_of(list) orelse return;
        const last = @max(selection.anchor.row, selection.end.row);
        for (body.hits[0..body.count]) |hit| {
            if (hit.row != last or hit.y + g.pitch > box.height) continue;
            return body.draw_selection_card(ctx, hit.y, box.width, box.height, g.pitch);
        }
    }

    fn draw_selection_card(
        body: *Body,
        ctx: *Context,
        row_y: f32,
        width: f32,
        height: f32,
        pitch: f32,
    ) Error!void {
        const scale = ctx.metrics.line / 20;
        const inset = 6 * scale;
        const card_height = 36 * scale;
        // Two buttons of `ymui.button`: the label, `lg` on each side, an `xs` gap and padding.
        const pad = ctx.metrics.gap(.lg);
        const labels = ctx.text_size(.ui, ADD_LABEL).width + ctx.text_size(.ui, NOW_LABEL).width;
        const content = labels + 4 * pad + 3 * ctx.metrics.gap(.xs);
        const border: f32 = @floatFromInt(ctx.metrics.border(.thin));
        const card_width = @min(width - 2 * inset, @ceil(content + 2 * border));
        if (card_width <= 0 or card_height > height) return;
        const below = row_y + pitch + inset;
        const above = @max(0, row_y - card_height - inset);
        const y = if (below + card_height <= height) below else above;
        const x = width - card_width - inset;
        body.selection_card = .{ .x = x, .y = y, .width = card_width, .height = card_height };
        const id = try ctx.make_id(@src(), .none);
        var declaration = ymui.element.box_declaration(ctx, .{
            .direction = .column,
            .width = .{ .fixed = card_width },
            .height = .{ .fixed = card_height },
            .padding = .xs,
            .gap = .xs,
            .border = .thin,
            .radius = .round,
            .fill = .raised,
            .align_x = .end,
        });
        declaration.floating = .{
            .offset = .{ .x = x, .y = y },
            .attach_to = .parent,
            .clip_to = .attached_parent,
            .z_index = ctx.layer.z() + 3,
        };
        try ctx.open(id, declaration, .{});
        defer ctx.close();
        // Add to prompt and Prompt open the comment box; the opener's button is its primary
        // (reference: src/gui/app_diff_sel.odin:216-218).
        _ = try ymui.row_begin(ctx, @src(), .{ .gap = .xs });
        defer ymui.row_end(ctx);
        const add = try ymui.button(ctx, @src(), ADD_LABEL, .{ .tag = "diff_selection_add" });
        const now = try ymui.button(ctx, @src(), NOW_LABEL, .{ .tag = "diff_selection_now" });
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
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "diff_comment_box",
            .width = .{ .percent = 1 },
            .height = .{ .fixed = height },
            .padding_x = .md,
            .padding_y = .toolbar_pad,
        });
        defer ymui.column_end(ctx);
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "diff_comment_card",
            .width = .grow,
            .height = .grow,
            .padding = .md,
            .gap = .toolbar_pad,
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .overlay_border = true,
            .radius = .card,
            .popup_shadow = true,
        });
        defer ymui.column_end(ctx);
        try body.draw_comment(ctx);
        return height;
    }

    /// The comment, then the keys and Cancel, Prompt and Add to prompt: right to left, the
    /// primary at the edge (reference: src/gui/app_diff_sel.odin:258-297).
    fn draw_comment(body: *Body, ctx: *Context) Error!void {
        var buffer: ymui.text_input.TextBuffer = .{
            .bytes = &body.comment_bytes,
            .len = body.comment_len,
        };
        _ = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
            .tag = "diff_comment",
            .placeholder = "Add a comment…",
            .placeholder_focused = true,
            .multiline = true,
            .lines = 2,
            .height = .grow,
            .focus = if (body.comment_focus) true else null,
        });
        body.comment_focus = false;
        body.comment_len = buffer.len;
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "diff_comment_foot",
            .width = .grow,
            .gap = .toolbar_pad,
            .align_y = .center,
        });
        defer ymui.row_end(ctx);
        _ = try ymui.box_begin(ctx, @src(), .{
            .width = .grow,
            .clip_x = true,
            .padding_left = .xs,
        });
        _ = try ymui.label(ctx, @src(), KEYS_HINT, .{
            .role = .small,
            .color = .faint_text,
            .wrap = .none,
        });
        ymui.box_end(ctx);
        if (try ymui.buttons.button(ctx, @src(), CANCEL_LABEL, .{
            .tag = "diff_comment_cancel",
            .variant = .subtle,
            .size = .medium,
        })) {
            body.close_comment();
            ctx.refresh(@src());
            return;
        }
        const order: [2]Pick = if (body.comment_now) .{ .add, .send } else .{ .send, .add };
        for (order) |pick| {
            const send = pick == .send;
            const primary = send == body.comment_now;
            if (try ymui.buttons.button(ctx, @src(), if (send) NOW_LABEL else ADD_LABEL, .{
                .key = .{ .number = @backingInt(pick) },
                .tag = if (send) "diff_comment_send" else "diff_comment_add",
                .variant = if (primary) .primary else .secondary,
                .size = .medium,
                .disabled = send and body.comment().len == 0,
            })) body.pick = pick;
        }
    }

    /// Draws the round `+` line-selection marker centred on the gutter separator of the hovered
    /// diff row, and refreshes when hover moves across rows or over the badge
    /// (reference: src/gui/app_diff_sel.odin:118-174).
    pub fn draw_hover_plus(body: *Body, ctx: *Context, list: ymui.Id, g: Geometry) Error!void {
        if (ctx.metrics.unit != .pixel) return;
        const dragging = if (body.selection) |s| s.dragging else false;
        var next_row: ?u32 = null;
        var next_plus = false;
        var plus_x: f32 = 0;
        var plus_y: f32 = 0;
        const scale = ctx.metrics.line / 20;
        const sz = @round(PLUS_DIAMETER * scale);
        if (!body.comment_open and !dragging) {
            if (ctx.target_of(list)) |target| {
                if (ctx.hovered(target)) {
                    const lx = ctx.pointer.x - target.box.x;
                    const ly = ctx.pointer.y - target.box.y;
                    const over_card = if (body.selection_card) |card|
                        card.contains(.{ .x = lx, .y = ly })
                    else
                        false;
                    if (!over_card) {
                        for (body.hits[0..body.count]) |hit| {
                            if (ly < hit.y or ly >= hit.y + g.pitch) continue;
                            const gutter = hit.text_x - g.separator - g.text_pad;
                            const px = @round(gutter + (g.separator - sz) / 2);
                            const py = @round(hit.y + (g.pitch - sz) / 2);
                            if (py >= 0) {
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
        var circle = ymui.element.box_declaration(ctx, .{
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
        const t = @max(@round(PLUS_ARM_THICKNESS * scale), 1);
        const l = @round(PLUS_ARM_LENGTH * scale);
        const cross_color: Color = if (next_plus) .strong else .text;
        const x0 = plus_x + @round((sz - l) / 2);
        const y0 = plus_y + @round((sz - l) / 2);
        const m0 = plus_x + @round((sz - t) / 2);
        const n0 = plus_y + @round((sz - t) / 2);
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
        var decl = ymui.element.box_declaration(ctx, .{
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
        marks: Marks,
    ) Error!void {
        const row = store.row(i);
        const gutter = g.gutter(store.section(file).digits);
        if (row.kind == .gap and ctx.metrics.unit == .pixel) {
            if (row.gap > 0) return draw_gap_count(ctx, g, gutter, i, row.gap);
            return draw_gap(ctx, g.pitch, i);
        }
        const pixels = ctx.metrics.unit == .pixel;
        const neutral: Color = if (pixels) .faint_text else .faint;
        const fill: Color, const ink: Color = switch (row.kind) {
            .added => .{ .diff_add, .success },
            .removed => .{ .diff_remove, .danger },
            .context, .note => .{ .none, neutral },
            .gap => .{ if (ctx.metrics.unit == .pixel) .code else .raised, .faint },
        };
        const source = store.original(i);
        const selected = if (body.selection) |s| s.range(i, @intCast(source.len)) else null;
        const line_selected = selected != null and body.selection.?.lines;
        const marked = body.revealed_row == i or line_selected;
        const height: ymui.element.Sizing = .{ .fixed = g.pitch };
        var tag_buf: [24]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "diff_line_{d}", .{i}) catch unreachable;
        const theme = &ctx.options.theme;
        const row_fill: Color = if (marked) .selection else fill;
        const row_tint: ?Rgba = if (line_selected and pixels) theme.diff_selection_bg else null;
        // A row is no clip container (the list clips): Clay keeps at most 100 clip containers,
        // also those of the last frame, and a far jump gives each row a new id. The reference
        // clips only scrolled text (src/gui/app_diff.odin:1093).
        // The fill is a light tint and the bar the solid ink: the syntax colors stay readable
        // (docs/lessons/decision/gui-diff-colors-light-red-green-tint-solid-sign-bar-syntax-c.md).
        try tinted_box(ctx, @src(), row_tint, .{
            .key = .{ .number = i },
            .tag = tag,
            .width = .{ .percent = 1 },
            .height = height,
            .fill = row_fill,
        });
        const bar: Color = if (marked) .accent else switch (row.kind) {
            .added, .removed => ink,
            else => .none,
        };
        // A 2 px sign bar as in the chat (lesson 127), then the rest of the gutter's lead:
        // the number and the code keep their x.
        const pixel_bar = @min(g.bar, 2 * ctx.metrics.line / 20);
        const solid = if (ctx.metrics.unit == .pixel) pixel_bar else g.bar;
        const theme_ink = if (marked) null else diff_ink(theme, row.kind);
        try stripe(ctx, @src(), solid, g.pitch, bar, theme_ink);
        try stripe(ctx, @src(), g.bar - solid, g.pitch, .none, null);
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .{ .fixed = gutter - g.bar - g.number_pad },
            .align_x = .end,
            .height = height,
        });
        if (row.number > 0) {
            var buf: [10]u8 = undefined;
            const n = std.mem.print(&buf, "{d}", .{row.number}) catch unreachable;
            const context_number = row.kind == .context and ctx.metrics.unit == .pixel;
            _ = try ymui.label(ctx, @src(), n, .{
                .role = .mono,
                .color = ink,
                .ink_override = if (context_number)
                    theme.diff_line_number
                else
                    diff_ink(theme, row.kind),
                .wrap = .none,
            });
        }
        ymui.row_end(ctx);
        try stripe(ctx, @src(), g.number_pad, g.pitch, .none, null);
        // The border covers the row fill. Adjacent strips meet at the snapped row edge.
        try stripe(ctx, @src(), g.separator, g.pitch, .border, null);
        try stripe(ctx, @src(), g.text_pad, g.pitch, .none, null);
        const line = store.text(i);
        const spans = store.spans(i);
        if (selected) |range| {
            const lo = sel.display_byte(source, range[0]);
            const hi = sel.display_byte(source, range[1]);
            try code(ctx, line[0..lo], 0, spans, .none);
            try code(ctx, line[lo..hi], lo, spans, if (marked) .none else .text_selection);
            try code(ctx, line[hi..], hi, spans, .none);
        } else if (row.kind == .gap and row.gap > 0) {
            var buffer: [32]u8 = undefined;
            const label = std.mem.print(&buffer, "{d} unmodified lines", .{row.gap}) catch
                unreachable;
            _ = try ymui.label(ctx, @src(), label, .{ .role = .small, .color = .faint });
        } else try marked_code(ctx, line, spans, marks);
        ymui.row_end(ctx);
        if (body.count < VISIBLE_MAX and row.kind != .gap and row.kind != .note) {
            body.hits[body.count] = .{
                .row = i,
                .file = file,
                .y = y,
                .text_x = gutter + g.separator + g.text_pad,
            };
            body.count += 1;
        }
    }
};

/// The theme's own ink of an added or removed row: its bar and its line number.
fn diff_ink(theme: *const ymui.command.Theme, kind: patch.RowKind) ?Rgba {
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
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .tag = tag,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = g.pitch },
        .fill = .code,
        .align_y = .center,
    });
    try stripe(ctx, @src(), gutter + g.separator + g.text_pad, g.pitch, .none, null);
    var buffer: [32]u8 = undefined;
    const label = std.mem.print(&buffer, "{d} unmodified lines", .{gap}) catch unreachable;
    _ = try ymui.label(ctx, @src(), label, .{
        .role = .small,
        .color = .faint_text,
        .wrap = .none,
    });
    ymui.row_end(ctx);
}

fn draw_gap(ctx: *Context, pitch: f32, index: u32) Error!void {
    var tag_buffer: [24]u8 = undefined;
    const tag = std.mem.print(&tag_buffer, "diff_line_{d}", .{index}) catch unreachable;
    _ = try ymui.column_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .tag = tag,
        .width = .{ .percent = 1 },
        .height = .{ .fixed = pitch },
        .fill = .code,
    });
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), "⋯", .{
        .role = .small,
        .color = .faint_text,
        .wrap = .none,
    });
    ymui.row_end(ctx);
    _ = try ymui.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = @floatFromInt(ctx.metrics.border(.thin)) },
        .fill = .border,
    });
    ymui.box_end(ctx);
    ymui.column_end(ctx);
}

const Rgba = ymui.command.Rgba;

fn tinted_box(
    ctx: *Context,
    src: std.lang.SourceLocation,
    tint: ?Rgba,
    options: ymui.element.BoxOptions,
) Error!void {
    const id = try ctx.make_id(src, options.key);
    try ymui.element.styled_open(ctx, id, .{
        .states = .{},
        .look = .{ .fill = options.fill },
        .fill_override = tint,
        .radius = .none,
        .border = .none,
    }, options);
}

fn code(
    ctx: *Context,
    bytes: []const u8,
    at: u32,
    spans: []const patch.Span,
    fill: Color,
) Error!void {
    if (bytes.len == 0) return;
    _ = try ymui.row_begin(ctx, @src(), .{ .key = .{ .number = at }, .fill = fill });
    try timeline_view.draw_code(.{}, ctx, bytes, 0, at, spans, .text);
    ymui.row_end(ctx);
}

/// The row's code with the find hits tinted; in pixel mode uses the find highlight hue with
/// alpha 110 + 1px border (alpha 220) for the current hit and alpha 45 for other hits.
/// reference: src/gui/app_diff_find.odin:89-113 (find_row)
fn marked_code(
    ctx: *Context,
    line: []const u8,
    spans: []const patch.Span,
    marks: Marks,
) Error!void {
    var at: u32 = 0;
    const pixels = ctx.metrics.unit == .pixel;
    for (marks.hits, 0..) |hit, n| {
        const start = @min(hit.start, line.len);
        const end = @min(hit.end, line.len);
        if (start < at or end <= start) continue;
        try code(ctx, line[at..start], at, spans, .none);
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
            const id = try ctx.make_id(@src(), .{ .number = start });
            try ymui.element.styled_open(ctx, id, .{
                .states = .{},
                .look = .{ .fill = if (current) .text_selection else .selection },
                .fill_override = fill,
                .radius = .inner,
                .border = if (current) .thin else .none,
            }, .{
                .key = .{ .number = start },
                .direction = .row,
                .fill = if (current) .text_selection else .selection,
                .border = if (current) .thin else .none,
                .border_color = .warning,
                .border_override = border,
                .radius = .inner,
            });
            try timeline_view.draw_code(.{}, ctx, line[start..end], 0, start, spans, .text);
            ymui.row_end(ctx);
        } else {
            const tint: ymui.command.ColorToken = if (current) .text_selection else .selection;
            try code(ctx, line[start..end], start, spans, tint);
        }
        at = end;
    }
    try code(ctx, line[at..], at, spans, .none);
}

fn new_selection(file: u32, point: sel.Position, x: f32, clicks: u8) sel.Selection {
    return .{
        .file = file,
        .anchor = point,
        .end = point,
        .lines = x < 0,
        .dragging = clicks == 1,
    };
}

fn stripe(
    ctx: *Context,
    src: std.lang.SourceLocation,
    w: f32,
    h: f32,
    fill: Color,
    tint: ?Rgba,
) Error!void {
    if (w == 0) return;
    try tinted_box(ctx, src, tint, .{
        .width = .{ .fixed = w },
        .height = .{ .fixed = h },
        .fill = fill,
    });
    ymui.box_end(ctx);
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
            const g = Geometry.of(c, @import("spacing.zig").CODE_FONT_DEFAULT);
            try self.body.draw_line(self.store, c, g, 0, 0, 0, .{});
        }
    };

    const visual_bg = comptime ymui.themes.hex("#2d1524");
    const kw_fg = comptime ymui.themes.hex("#a1495c");

    // 1) Targino line selection and character selection: Visual bg #2d1524, syntax fg unchanged.
    for ([_]bool{ true, false }) |lines_mode| {
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 200 }, 1));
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
        const frame = try ymui.renderer.run_frame(ctx, &t, &screen);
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
        const ctx = try Context.create(gpa, .{ .theme = ymui.themes.theme(.nord) });
        defer ctx.destroy(gpa);
        var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 200 }, 1));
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
        const frame = try ymui.renderer.run_frame(ctx, &t, &screen);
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
