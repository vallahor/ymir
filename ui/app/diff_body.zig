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
    comment_bytes: [COMMENT_BYTES_MAX]u8 = undefined,
    comment_len: u32 = 0,
    comment_open: bool = false,
    comment_focus: bool = false,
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
        body.comment_focus = false;
        body.comment_len = 0;
    }

    pub fn comment(body: *const Body) []const u8 {
        return std.mem.trim(u8, body.comment_bytes[0..body.comment_len], " \t\r\n");
    }

    /// The action stays by the last selected row and does not change the scroll position.
    pub fn draw_selection(body: *Body, ctx: *Context, list: ymui.Id, g: Geometry) Error!bool {
        const selection = body.selection orelse return false;
        if (!selection.lines or ctx.metrics.unit != .pixel) return false;
        var confirm = false;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.action != .press) continue;
            if (key.code == .escape and key.mods.is_none()) {
                if (body.comment_open) body.close_comment() else body.clear_selection();
                ctx.handle(event, @src());
                ctx.refresh(@src());
                return false;
            }
            if (body.comment_open and key.code == .enter and key.mods.is_command()) {
                ctx.handle(event, @src());
                confirm = true;
            }
        }
        if (selection.dragging) return false;
        const box = ctx.box_of(list) orelse return false;
        const last = @max(selection.anchor.row, selection.end.row);
        for (body.hits[0..body.count]) |hit| {
            if (hit.row != last or hit.y + g.pitch > box.height) continue;
            const clicked = try body.draw_selection_card(ctx, hit.y, box.width, box.height, g.pitch);
            return clicked or confirm;
        }
        return false;
    }

    fn draw_selection_card(
        body: *Body,
        ctx: *Context,
        row_y: f32,
        width: f32,
        height: f32,
        pitch: f32,
    ) Error!bool {
        const scale = ctx.metrics.line / 20;
        const inset = 6 * scale;
        const card_height = (if (body.comment_open) @as(f32, 112) else 36) * scale;
        const preferred_width: f32 = if (body.comment_open) 450 else 160;
        const card_width = @min(width - 2 * inset, preferred_width * scale);
        if (card_width <= 0 or card_height > height) return false;
        const below = row_y + pitch + inset;
        const above = @max(0, row_y - card_height - inset);
        const y = if (below + card_height <= height) below else above;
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
            .offset = .{ .x = width - card_width - inset, .y = y },
            .attach_to = .parent,
            .clip_to = .attached_parent,
            .z_index = ctx.layer.z() + 1,
        };
        try ctx.open(id, declaration, .{});
        defer ctx.close();
        if (body.comment_open) return body.draw_comment(ctx);
        if (try ymui.button(ctx, @src(), ADD_LABEL, .{ .tag = "diff_selection_add" })) {
            body.comment_open = true;
            body.comment_focus = true;
            ctx.refresh(@src());
        }
        return false;
    }

    fn draw_comment(body: *Body, ctx: *Context) Error!bool {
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
            .focus = if (body.comment_focus) true else null,
        });
        body.comment_focus = false;
        body.comment_len = buffer.len;
        _ = try ymui.row_begin(ctx, @src(), .{ .gap = .xs });
        defer ymui.row_end(ctx);
        if (try ymui.button(ctx, @src(), "Cancel", .{ .tag = "diff_comment_cancel" })) {
            body.close_comment();
            ctx.refresh(@src());
            return false;
        }
        return ymui.button(ctx, @src(), ADD_LABEL, .{ .tag = "diff_comment_add" });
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
        if (row.kind == .gap and ctx.metrics.unit == .pixel) {
            return draw_gap(ctx, g.pitch, i);
        }
        const gutter = g.gutter(store.section(file).digits);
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
        const marked = body.revealed_row == i or (selected != null and body.selection.?.lines);
        const height: ymui.element.Sizing = .{ .fixed = g.pitch };
        var tag_buf: [24]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "diff_line_{d}", .{i}) catch unreachable;
        const theme = &ctx.options.theme;
        const row_fill: Color = if (marked) .selection else fill;
        // A row is no clip container (the list clips): Clay keeps at most 100 clip containers,
        // also those of the last frame, and a far jump gives each row a new id. The reference
        // clips only scrolled text (src/gui/app_diff.odin:1093).
        // The fill is a light tint and the bar the solid ink: the syntax colors stay readable
        // (docs/lessons/decision/gui-diff-colors-light-red-green-tint-solid-sign-bar-syntax-c.md).
        try tinted_box(ctx, @src(), null, .{
            .key = .{ .number = i },
            .tag = tag,
            .width = .{ .percent = 1 },
            .height = height,
            .fill = row_fill,
        });
        const gutter_color = if (marked and pixels) theme.diff_selection_gutter else null;
        if (gutter_color) |color| {
            try tinted_box(ctx, @src(), color, .{
                .width = .{ .fixed = gutter },
                .height = height,
                .fill = row_fill,
            });
        }
        const bar: Color = if (marked) .accent else switch (row.kind) {
            .added, .removed => ink,
            else => .none,
        };
        // A 2 px sign bar as in the chat (lesson 127), then the rest of the gutter's lead:
        // the number and the code keep their x.
        const pixel_bar = @min(g.bar, 2 * ctx.metrics.line / 20);
        const solid = if (ctx.metrics.unit == .pixel) pixel_bar else g.bar;
        try stripe(ctx, @src(), solid, g.pitch, bar, null);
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
                .ink_override = if (context_number) ctx.options.theme.diff_line_number else null,
                .wrap = .none,
            });
        }
        ymui.row_end(ctx);
        try stripe(ctx, @src(), g.number_pad, g.pitch, .none, null);
        if (gutter_color != null) ymui.row_end(ctx);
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
        .lines = x < 0 or clicks >= 3,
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
