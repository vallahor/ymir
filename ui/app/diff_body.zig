//! Layout and input for the rows between file headers. Keep hit boxes for the visible window
//! only. A large patch must not allocate one layout element for each source line.
const std = @import("std");
const ymui = @import("ymui");
const patch = @import("diff_patch.zig");
const sel = @import("diff_selection.zig");
const timeline_view = @import("timeline_view.zig");

const Error = ymui.context.Error;
const Color = ymui.command.ColorToken;
const Context = ymui.Context;
const VISIBLE_MAX = 256;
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
            .number_lead = if (pixel) 8 * scale else 0,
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
    hits: [VISIBLE_MAX]Hit = undefined,
    count: u16 = 0,
    selection: ?sel.Selection = null,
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
                    } else {
                        body.selection = .{
                            .file = hit.file,
                            .anchor = pos,
                            .end = pos,
                            .lines = x < 0 or mouse.clicks >= 3,
                            .dragging = mouse.clicks == 1,
                        };
                        if (mouse.clicks == 2 and x >= 0) {
                            const bounds = sel.word(source, pos.byte);
                            body.selection.?.anchor.byte = bounds[0];
                            body.selection.?.end.byte = bounds[1];
                        }
                    }
                    ctx.capture_set(id);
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
            }
        }
    }

    pub fn draw_line(
        body: *Body,
        store: *const patch.Store,
        ctx: *Context,
        g: Geometry,
        file: u32,
        i: u32,
        y: f32,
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
        const marked = selected != null and body.selection.?.lines;
        const height: ymui.element.Sizing = .{ .fixed = g.pitch };
        var tag_buf: [24]u8 = undefined;
        const tag = std.mem.print(&tag_buf, "diff_line_{d}", .{i}) catch unreachable;
        const theme = &ctx.options.theme;
        const change = if (pixels) change_tints(theme, row.kind, fill, ink) else null;
        const row_fill: Color = if (marked) .selection else fill;
        const row_ink = if (marked) null else if (change) |colors| colors.fill else null;
        try tinted_box(ctx, @src(), row_ink, .{
            .key = .{ .number = i },
            .tag = tag,
            .width = .{ .percent = 1 },
            .height = height,
            .fill = row_fill,
            .clip_x = true,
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
        const bar_ink = if (marked) null else if (change) |colors| colors.bar else null;
        try stripe(ctx, @src(), g.bar, g.pitch, bar, bar_ink);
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
        } else try code(ctx, line, 0, spans, .none);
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
        .clip_x = true,
        .clip_y = true,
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
const ChangeTints = struct { fill: Rgba, bar: Rgba };

fn change_tints(
    theme: *const ymui.command.Theme,
    kind: patch.RowKind,
    fill: Color,
    ink: Color,
) ?ChangeTints {
    const reference_gutter = switch (kind) {
        .added => theme.diff_add_gutter,
        .removed => theme.diff_remove_gutter,
        .context, .note, .gap => return null,
    };
    const mix = ymui.themes.mix;
    const base = theme.rgba(fill);
    const tint = if (reference_gutter) |color| mix(base, color, 70) else base;
    const muted = mix(theme.rgba(theme.panel_fill), tint, 55);
    return .{ .fill = muted, .bar = mix(muted, theme.rgba(ink), 28) };
}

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
