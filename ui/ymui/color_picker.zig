//! A swatch trigger with an anchored palette and an editable RGB or RGBA hex value.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const id_file = @import("id.zig");
const command = @import("command.zig");
const metrics = @import("metrics.zig");
const popover = @import("popover.zig");
const text_input = @import("text_input.zig");
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

const COLUMNS = 6;
pub const PALETTE_MAX = 24;
const HEX_BYTES = 9;

pub const ColorPickerOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    popup_tag: []const u8 = "",
    palette_tag: []const u8 = "",
    hex_tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    size: metrics.ControlSize = .medium,
    side: popover.Side = .below,
    palette: []const command.Rgba = &.{},
};

pub const Result = struct {
    changed: bool = false,
    opened: bool = false,
    closed: bool = false,
};

const State = struct {
    open: bool = false,
    cursor: u8 = 0,
    draft: [HEX_BYTES]u8 = @splat(0),
    len: u8 = 0,
    invalid: bool = false,
};

pub const HexError = error{InvalidHexColor};

/// Accept #RRGGBB or #RRGGBBAA; the leading '#' is optional.
pub fn parse_hex(text: []const u8) HexError!command.Rgba {
    const hex = if (text.len > 0 and text[0] == '#') text[1..] else text;
    if (hex.len != 6 and hex.len != 8) return error.InvalidHexColor;
    var channels: [4]u8 = .{ 0, 0, 0, 255 };
    for (channels[0 .. hex.len / 2], 0..) |*channel, index| {
        const high = try nibble(hex[2 * index]);
        const low = try nibble(hex[2 * index + 1]);
        channel.* = high * 16 + low;
    }
    return .{ .r = channels[0], .g = channels[1], .b = channels[2], .a = channels[3] };
}

fn nibble(byte: u8) HexError!u8 {
    return switch (byte) {
        '0'...'9' => byte - '0',
        'a'...'f' => byte - 'a' + 10,
        'A'...'F' => byte - 'A' + 10,
        else => error.InvalidHexColor,
    };
}

fn hex_text(bytes: *[HEX_BYTES]u8, color: command.Rgba) []const u8 {
    // Each channel occupies two hex digits.
    return if (color.a == 255)
        std.mem.print(bytes, "#{X:0>2}{X:0>2}{X:0>2}", .{ color.r, color.g, color.b }) catch
            unreachable
    else
        std.mem.print(bytes, "#{X:0>2}{X:0>2}{X:0>2}{X:0>2}", .{
            color.r, color.g, color.b, color.a,
        }) catch unreachable;
}

/// Open the palette with Enter or a click. Use the arrows and Enter, or Tab to the hex field.
/// Enter in the hex field commits a valid color. The caller must bound the palette length.
pub fn color_picker(
    ctx: *Context,
    src: SourceLocation,
    value: *command.Rgba,
    options: ColorPickerOptions,
) Error!Result {
    assert(options.palette.len <= PALETTE_MAX);
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    const hit = try element.interact(ctx, src, id, .{
        .tab_index = options.tab_index,
        .disabled = options.disabled,
    });
    if (options.disabled) state.open = false;
    if (hit.fired()) state.open = !state.open;
    try draw_trigger(ctx, hit, value.*, &options);

    const padding: f32 = @floatFromInt(element.box_padding(&ctx.metrics, .sm, .thin));
    const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const height = ctx.metrics.control_height(options.size);
    const rows = @divCeil(options.palette.len, COLUMNS);
    const palette_height = if (rows > 0) height * @as(f32, @floatFromInt(rows)) + gap else 0;
    const popup = try popover.popover_begin(ctx, @src(), id, &state.open, .{
        .key = .{ .number = @backingInt(id) },
        .tag = options.popup_tag,
        .side = options.side,
        .width = 2 * padding + COLUMNS * cell_width(ctx, options.size),
        .height = 2 * padding + palette_height + hex_height(ctx, options.size),
    });
    var result: Result = .{ .opened = popup.opened, .closed = popup.closed != null };
    if (popup.card == null) return result;
    defer popover.popover_end(ctx);
    if (popup.opened) {
        state.len = @intCast(hex_text(&state.draft, value.*).len);
        state.invalid = false;
        state.cursor = 0;
        for (options.palette, 0..) |color, index| {
            if (!std.meta.eql(color, value.*)) continue;
            state.cursor = @intCast(index);
            break;
        }
    }
    const picked = try popup_content(ctx, state, value.*, popup.opened, &options);
    if (picked) |color| {
        result.changed = !std.meta.eql(value.*, color);
        value.* = color;
        state.open = false;
        ctx.focus = id;
        ctx.refresh(src);
    }
    return result;
}

fn popup_content(
    ctx: *Context,
    state: *State,
    value: command.Rgba,
    opened: bool,
    options: *const ColorPickerOptions,
) Error!?command.Rgba {
    const picked = if (options.palette.len > 0)
        try palette(ctx, state, value, opened, options)
    else
        null;
    var draft = text_input.TextBuffer.init(&state.draft);
    draft.len = state.len;
    if (opened) draft.caret_to = draft.len;
    const input = try text_input.text_input(ctx, @src(), &draft, .{
        .tag = options.hex_tag,
        .role = .mono,
        .accessible_label = "Hex color",
        .enter = .submit,
        .height = .{ .fixed = hex_height(ctx, options.size) },
        .invalid = state.invalid,
        .focus = if (opened and options.palette.len == 0) true else null,
    });
    state.len = @intCast(draft.len);
    const parsed = parse_hex(draft.text()) catch null;
    if (input.changed or input.submitted) {
        const invalid = parsed == null;
        if (state.invalid != invalid) ctx.refresh(@src());
        state.invalid = invalid;
    }
    if (picked) |color| return color;
    return if (input.submitted) parsed else null;
}

fn hex_height(ctx: *const Context, size: metrics.ControlSize) f32 {
    const frame = &ctx.metrics;
    if (frame.unit == .pixel) return frame.control_height(size);
    return frame.line + @as(f32, @floatFromInt(2 * frame.border(.focus)));
}

fn cell_width(ctx: *const Context, size: metrics.ControlSize) f32 {
    return if (ctx.metrics.unit == .cell) 4 else ctx.metrics.control_height(size);
}

fn palette_source() SourceLocation {
    return @src();
}

fn palette(
    ctx: *Context,
    state: *State,
    value: command.Rgba,
    opened: bool,
    options: *const ColorPickerOptions,
) Error!?command.Rgba {
    const colors = options.palette;
    assert(colors.len > 0);
    assert(colors.len <= PALETTE_MAX);
    const count: u8 = @intCast(colors.len);
    const id = try ctx.make_id(@src(), .none);
    if (opened) ctx.focus = id;
    const group = try element.interact(ctx, @src(), id, .{ .tab = .field, .click = false });
    state.cursor = @min(state.cursor, count - 1);
    var picked: ?u8 = null;
    var faces: [PALETTE_MAX]element.Interaction = undefined;
    for (faces[0..colors.len], 0..) |*face, index| {
        const row = id_file.make(id, palette_source(), .{ .number = index / COLUMNS });
        const swatch_id = id_file.make(row, palette_source(), .{ .number = index });
        face.* = try element.interact(ctx, @src(), swatch_id, .{ .tab = null });
        if (face.clicked) picked = @intCast(index);
    }
    if (group.focused) {
        if (palette_keys(ctx, state, count)) |index| picked = index;
    }
    if (picked) |index| state.cursor = index;
    try element.box_open(ctx, id, .{
        .tag = options.palette_tag,
        .semantic = .group,
        .accessible_label = "Color palette",
        .direction = .column,
    });
    defer ctx.close();
    try draw_palette(ctx, value, &faces, group.ring, state.cursor, options);
    return if (picked) |index| colors[index] else null;
}

fn palette_keys(ctx: *Context, state: *State, count: u8) ?u8 {
    var picked: ?u8 = null;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (!key.mods.is_none()) continue;
        switch (key.code) {
            .left => state.cursor -|= 1,
            .right => state.cursor = @min(state.cursor + 1, count - 1),
            .up => state.cursor -|= COLUMNS,
            .down => state.cursor = @min(state.cursor + COLUMNS, count - 1),
            .home => state.cursor = 0,
            .end => state.cursor = count - 1,
            .enter => picked = state.cursor,
            .codepoint => if (key.codepoint == ' ') {
                picked = state.cursor;
            } else continue,
            else => continue,
        }
        ctx.handle(event, @src());
    }
    return picked;
}

fn draw_palette(
    ctx: *Context,
    value: command.Rgba,
    faces: *const [PALETTE_MAX]element.Interaction,
    ring: bool,
    cursor: u8,
    options: *const ColorPickerOptions,
) Error!void {
    const count = options.palette.len;
    const height = ctx.metrics.control_height(options.size);
    for (0..@divCeil(count, COLUMNS)) |row| {
        _ = try element.box_begin(ctx, palette_source(), .{
            .key = .{ .number = row },
            .height = .{ .fixed = height },
        });
        defer ctx.close();
        const start = row * COLUMNS;
        for (start..@min(start + COLUMNS, count)) |index| {
            const color = options.palette[index];
            var states = faces[index].states(std.meta.eql(value, color), false);
            states.focus = ring and cursor == index;
            const id = try ctx.make_id(palette_source(), .{ .number = index });
            var bytes: [HEX_BYTES]u8 = undefined;
            var tags: [96]u8 = undefined;
            const tag = if (options.palette_tag.len == 0) "" else std.mem.print(&tags, "{s}.{d}", .{
                options.palette_tag, index,
            }) catch "";
            var look = element.resolve(ctx, .segment, .none, states);
            if (states.focus and ctx.metrics.unit == .pixel) look.border = .focus;
            try element.styled_open(ctx, id, look, .{
                .tag = tag,
                .width = .{ .fixed = cell_width(ctx, options.size) },
                .height = .grow,
                .align_x = .center,
                .align_y = .center,
                .overlay_border = true,
                .semantic = .button,
                .accessible_label = hex_text(&bytes, color),
            });
            defer ctx.close();
            try swatch(ctx, color, options.size);
            if (ctx.metrics.unit == .cell and (states.focus or states.on)) {
                _ = try element.label(ctx, @src(), if (states.focus) "›" else "•", .{
                    .color = look.text(),
                    .wrap = .none,
                });
            }
        }
    }
}

fn draw_trigger(
    ctx: *Context,
    hit: element.Interaction,
    color: command.Rgba,
    options: *const ColorPickerOptions,
) Error!void {
    var bytes: [HEX_BYTES]u8 = undefined;
    const hex = hex_text(&bytes, color);
    var look = element.resolve(ctx, .input, .none, hit.states(false, options.disabled));
    if (ctx.metrics.unit == .cell) look.border = .none;
    try element.styled_open(ctx, hit.id, look, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = hex,
        .height = .{ .fixed = ctx.metrics.control_height(options.size) },
        .padding_x = .sm,
        .gap = .sm,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ctx.close();
    try swatch(ctx, color, options.size);
    _ = try element.label(ctx, @src(), hex, .{
        .color = look.text(),
        .mods = look.focus_mark(&ctx.metrics),
        .role = .mono,
        .wrap = .none,
    });
}

fn swatch(ctx: *Context, color: command.Rgba, size: metrics.ControlSize) Error!void {
    const pixel = ctx.metrics.unit == .pixel;
    const side = if (pixel) ctx.metrics.control_height(size) * 0.6 else 2;
    const id = try ctx.make_id(@src(), .none);
    var look = element.resolve(ctx, .check, .none, .{});
    look.look.fill = .surface;
    look.fill_override = color; // The fill is the caller's value, not a theme color.
    if (!pixel) look.border = .none;
    try element.styled_open(ctx, id, look, .{
        .width = .{ .fixed = side },
        .height = .{ .fixed = if (pixel) side else ctx.metrics.line },
        .overlay_border = true,
    });
    ctx.close();
}
