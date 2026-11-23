//! A swatch trigger with an anchored palette, hex input and optional channel controls.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const component = @import("component.zig");
const sliders = @import("slider.zig");
const id_file = @import("id.zig");
const command = @import("command.zig");
const metrics = @import("metrics.zig");
const popover = @import("popover.zig");
const text_input = @import("text_input.zig");
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Rgba = command.Rgba;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

const COLUMNS = 6;
pub const PALETTE_MAX = 24;
pub const FEATURED_MAX = 12;
const CHANNEL_ROWS = 4;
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
    palette: []const Rgba = &.{},
    /// An optional first group of swatches, kept separate from the main palette.
    featured: []const Rgba = &.{},
    featured_tag: []const u8 = "",
    /// Add RGB and HSL tabs with live color edits and an independent alpha slider.
    channel_controls: bool = false,
    mode_tag: []const u8 = "",
    channel_tag: []const u8 = "",
};

pub const Result = struct {
    changed: bool = false,
    opened: bool = false,
    closed: bool = false,
};

const State = struct {
    open: bool = false,
    cursor: u8 = 0,
    featured_cursor: u8 = 0,
    mode: Mode = .palette,
    last_color: Rgba = .{},
    hsl: Hsl = .{},
    draft: [HEX_BYTES]u8 = @splat(0),
    len: u8 = 0,
    invalid: bool = false,
};

const Mode = enum(u8) { palette, rgb, hsl };

const Hsl = struct {
    hue: f32 = 0,
    saturation: f32 = 0,
    lightness: f32 = 0,

    fn from_rgb(color: Rgba) Hsl {
        const red = fraction(color.r);
        const green = fraction(color.g);
        const blue = fraction(color.b);
        const high = @max(red, green, blue);
        const low = @min(red, green, blue);
        const delta = high - low;
        const lightness = (high + low) * 0.5;
        if (delta == 0) return .{ .lightness = lightness };
        const sector = if (high == red) (green - blue) / delta else if (high == green)
            (blue - red) / delta + 2
        else
            (red - green) / delta + 4;
        return .{
            .hue = @mod(sector * 60, 360),
            .saturation = @min(1, delta / (1 - @abs(2 * lightness - 1))),
            .lightness = lightness,
        };
    }

    fn to_rgb(hsl: Hsl, alpha: u8) Rgba {
        assert(hsl.hue >= 0 and hsl.hue <= 360);
        assert(hsl.saturation >= 0 and hsl.saturation <= 1);
        assert(hsl.lightness >= 0 and hsl.lightness <= 1);
        const sector = @mod(hsl.hue, 360) / 60;
        const chroma = (1 - @abs(2 * hsl.lightness - 1)) * hsl.saturation;
        const middle = chroma * (1 - @abs(@mod(sector, 2) - 1));
        const shift = hsl.lightness - chroma * 0.5;
        const channels: [3]f32 = switch (@as(u3, @intFromFloat(sector))) {
            0 => .{ chroma, middle, 0 },
            1 => .{ middle, chroma, 0 },
            2 => .{ 0, chroma, middle },
            3 => .{ 0, middle, chroma },
            4 => .{ middle, 0, chroma },
            5 => .{ chroma, 0, middle },
            else => unreachable,
        };
        return .{
            .r = quantize(channels[0] + shift),
            .g = quantize(channels[1] + shift),
            .b = quantize(channels[2] + shift),
            .a = alpha,
        };
    }
};

fn fraction(value: u8) f32 {
    return @as(f32, @floatFromInt(value)) / 255;
}

fn quantize(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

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
    assert(options.featured.len <= FEATURED_MAX);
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
    const rows = @divCeil(options.palette.len, COLUMNS) + @divCeil(options.featured.len, COLUMNS);
    var panel = height * @as(f32, @floatFromInt(rows));
    if (options.palette.len > 0 and options.featured.len > 0) panel += gap;
    if (options.channel_controls) {
        const controls = CHANNEL_ROWS * ctx.metrics.line + (CHANNEL_ROWS - 1) * gap;
        panel = @max(panel, controls) + ctx.metrics.control_height(.medium) + gap;
    }
    if (panel > 0) panel += gap;
    const width = COLUMNS * cell_width(ctx, options.size);
    const extra = if (options.channel_controls) (if (ctx.metrics.unit == .cell)
        10 * ctx.metrics.line
    else
        4 * ctx.metrics.line) else 0;
    const popup = try popover.popover_begin(ctx, @src(), id, &state.open, .{
        .key = .{ .number = @backingInt(id) },
        .tag = options.popup_tag,
        .side = options.side,
        .width = 2 * padding + width + extra,
        .height = 2 * padding + panel + hex_height(ctx, options.size),
    });
    var result: Result = .{ .opened = popup.opened, .closed = popup.closed != null };
    if (popup.card == null) return result;
    defer popover.popover_end(ctx);
    if (popup.opened or !std.meta.eql(state.last_color, value.*)) {
        sync_color(state, value.*);
        state.hsl = .from_rgb(value.*);
    }
    if (popup.opened) {
        state.cursor = cursor_of(options.palette, value.*);
        state.featured_cursor = cursor_of(options.featured, value.*);
    }
    if (!options.channel_controls) state.mode = .palette;
    const before = value.*;
    const picked = try popup_content(ctx, state, value, popup.opened, &options);
    if (picked) |color| {
        value.* = color;
        state.open = false;
        ctx.focus = id;
        ctx.refresh(src);
    }
    result.changed = !std.meta.eql(before, value.*);
    if (result.changed) ctx.refresh(src);
    return result;
}

fn sync_color(state: *State, value: Rgba) void {
    state.last_color = value;
    state.len = @intCast(hex_text(&state.draft, value).len);
    state.invalid = false;
}

fn cursor_of(colors: []const Rgba, value: Rgba) u8 {
    assert(colors.len <= PALETTE_MAX);
    for (colors, 0..) |color, index| {
        if (std.meta.eql(color, value)) return @intCast(index);
    }
    return 0;
}

fn popup_content(
    ctx: *Context,
    state: *State,
    value: *Rgba,
    opened: bool,
    options: *const ColorPickerOptions,
) Error!?Rgba {
    const changed_mode = if (options.channel_controls)
        try mode_tabs(ctx, state, options)
    else
        false;
    const picked = if (state.mode == .palette)
        try palettes(ctx, state, value.*, opened, options)
    else
        null;
    const before = value.*;
    if (state.mode != .palette) try draw_channels(ctx, state, value, options);
    const changed = !std.meta.eql(before, value.*);
    if (changed) sync_color(state, value.*);
    const focus_hex = opened and state.mode == .palette and
        options.palette.len == 0 and options.featured.len == 0;
    return hex_input(ctx, state, options, .{
        .reset = opened or changed or changed_mode,
        .focus = focus_hex,
        .picked = picked,
    });
}

const HexInput = struct { reset: bool, focus: bool, picked: ?Rgba };

fn hex_input(
    ctx: *Context,
    state: *State,
    options: *const ColorPickerOptions,
    request: HexInput,
) Error!?Rgba {
    var draft = text_input.TextBuffer.init(&state.draft);
    draft.len = state.len;
    if (request.reset) draft.caret_to = draft.len;
    const input = try text_input.text_input(ctx, @src(), &draft, .{
        .tag = options.hex_tag,
        .role = .mono,
        .accessible_label = "Hex color",
        .enter = .submit,
        .height = .{ .fixed = hex_height(ctx, options.size) },
        .invalid = state.invalid,
        .focus = if (request.focus) true else null,
    });
    state.len = @intCast(draft.len);
    const parsed = parse_hex(draft.text()) catch null;
    if (input.changed or input.submitted) {
        const invalid = parsed == null;
        if (state.invalid != invalid) ctx.refresh(@src());
        state.invalid = invalid;
    }
    if (request.picked) |color| return color;
    return if (input.submitted) parsed else null;
}

fn mode_tabs(ctx: *Context, state: *State, options: *const ColorPickerOptions) Error!bool {
    var index: u32 = @backingInt(state.mode);
    const changed = try component.segmented(ctx, @src(), &.{ "Palette", "RGB", "HSL" }, &index, .{
        .tag = options.mode_tag,
        .accessible_label = "Color mode",
    });
    state.mode = @fromBackingInt(@as(u8, @intCast(index)));
    return changed;
}

const Channel = enum(u8) {
    red,
    green,
    blue,
    hue,
    saturation,
    lightness,
    alpha,

    fn label(channel: Channel) []const u8 {
        return switch (channel) {
            .red => "Red",
            .green => "Green",
            .blue => "Blue",
            .hue => "Hue",
            .saturation => "Saturation",
            .lightness => "Lightness",
            .alpha => "Alpha",
        };
    }

    fn maximum(channel: Channel) f32 {
        return switch (channel) {
            .hue => 360,
            .saturation, .lightness => 100,
            .red, .green, .blue, .alpha => 255,
        };
    }

    fn read(channel: Channel, color: Rgba, hsl: Hsl) f32 {
        return switch (channel) {
            .hue => @round(hsl.hue),
            .saturation => @round(hsl.saturation * 100),
            .lightness => @round(hsl.lightness * 100),
            .red => @floatFromInt(color.r),
            .green => @floatFromInt(color.g),
            .blue => @floatFromInt(color.b),
            .alpha => @floatFromInt(color.a),
        };
    }

    fn write(channel: Channel, value: f32, color: *Rgba, hsl: *Hsl) void {
        switch (channel) {
            .red => color.r = @intFromFloat(value),
            .green => color.g = @intFromFloat(value),
            .blue => color.b = @intFromFloat(value),
            .alpha => color.a = @intFromFloat(value),
            .hue => hsl.hue = value,
            .saturation => hsl.saturation = value / 100,
            .lightness => hsl.lightness = value / 100,
        }
    }
};

fn draw_channels(
    ctx: *Context,
    state: *State,
    color: *Rgba,
    options: *const ColorPickerOptions,
) Error!void {
    const ordered: [CHANNEL_ROWS]Channel = switch (state.mode) {
        .palette => unreachable,
        .rgb => .{ .red, .green, .blue, .alpha },
        .hsl => .{ .hue, .saturation, .lightness, .alpha },
    };
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .direction = .column, .gap = .sm });
    defer ctx.close();
    var changed_color = false;
    for (ordered) |channel| {
        var value = channel.read(color.*, state.hsl);
        if (try channel_row(ctx, channel, &value, options.channel_tag)) {
            channel.write(value, color, &state.hsl);
            changed_color = changed_color or channel != .alpha;
        }
    }
    if (changed_color) switch (state.mode) {
        .palette => unreachable,
        .hsl => color.* = state.hsl.to_rgb(color.a),
        .rgb => state.hsl = .from_rgb(color.*),
    };
}

fn channel_row(ctx: *Context, channel: Channel, value: *f32, prefix: []const u8) Error!bool {
    _ = try element.box_begin(ctx, @src(), .{
        .key = .{ .number = @backingInt(channel) },
        .width = .grow,
        .height = .{ .fixed = ctx.metrics.line },
        .gap = .sm,
        .align_y = .center,
    });
    defer ctx.close();
    const name = channel.label();
    try channel_label(ctx, name, ctx.text_size(.small, "Saturation").width, .start);
    var tags: [96]u8 = undefined;
    const tag = if (prefix.len == 0) "" else std.mem.print(&tags, "{s}.{s}", .{
        prefix, @tagName(channel),
    }) catch "";
    const changed = try sliders.slider(ctx, @src(), value, .{
        .tag = tag,
        .accessible_label = name,
        .max = channel.maximum(),
        .step = 1,
        .width = .grow,
    });
    var digits: [3]u8 = undefined; // A channel is at most 360.
    const display = std.mem.print(&digits, "{d}", .{@as(u16, @intFromFloat(value.*))}) catch
        unreachable;
    try channel_label(ctx, display, ctx.text_size(.small, "000").width, .end);
    return changed;
}

fn channel_label(ctx: *Context, text: []const u8, width: f32, alignment: element.Align) Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .key = .{ .number = @backingInt(alignment) },
        .width = .{ .fixed = width },
        .align_x = alignment,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), text, .{ .role = .small, .wrap = .none });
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

fn palettes(
    ctx: *Context,
    state: *State,
    value: Rgba,
    opened: bool,
    options: *const ColorPickerOptions,
) Error!?Rgba {
    const featured = options.featured.len > 0;
    var pick: ?Rgba = null;
    if (featured) {
        var first = options.*;
        first.palette = options.featured;
        first.palette_tag = options.featured_tag;
        pick = try palette(ctx, @src(), &state.featured_cursor, value, opened, &first);
    }
    if (options.palette.len > 0) {
        const next = try palette(ctx, @src(), &state.cursor, value, opened and !featured, options);
        if (next) |color| pick = color;
    }
    return pick;
}

fn palette(
    ctx: *Context,
    src: SourceLocation,
    cursor: *u8,
    value: command.Rgba,
    opened: bool,
    options: *const ColorPickerOptions,
) Error!?command.Rgba {
    const colors = options.palette;
    assert(colors.len > 0);
    assert(colors.len <= PALETTE_MAX);
    const count: u8 = @intCast(colors.len);
    const id = try ctx.make_id(src, .none);
    if (opened) ctx.focus = id;
    const group = try element.interact(ctx, @src(), id, .{ .tab = .field, .click = false });
    cursor.* = @min(cursor.*, count - 1);
    var picked: ?u8 = null;
    var faces: [PALETTE_MAX]element.Interaction = undefined;
    for (faces[0..colors.len], 0..) |*face, index| {
        const row = id_file.make(id, palette_source(), .{ .number = index / COLUMNS });
        const swatch_id = id_file.make(row, palette_source(), .{ .number = index });
        face.* = try element.interact(ctx, @src(), swatch_id, .{ .tab = null });
        if (face.clicked) picked = @intCast(index);
    }
    if (group.focused) {
        if (palette_keys(ctx, cursor, count)) |index| picked = index;
    }
    if (picked) |index| cursor.* = index;
    try element.box_open(ctx, id, .{
        .tag = options.palette_tag,
        .semantic = .group,
        .accessible_label = "Color palette",
        .direction = .column,
    });
    defer ctx.close();
    try draw_palette(ctx, value, &faces, group.ring, cursor.*, options);
    return if (picked) |index| colors[index] else null;
}

fn palette_keys(ctx: *Context, cursor: *u8, count: u8) ?u8 {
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
            .left => cursor.* -|= 1,
            .right => cursor.* = @min(cursor.* + 1, count - 1),
            .up => cursor.* -|= COLUMNS,
            .down => cursor.* = @min(cursor.* + COLUMNS, count - 1),
            .home => cursor.* = 0,
            .end => cursor.* = count - 1,
            .enter => picked = cursor.*,
            .codepoint => if (key.codepoint == ' ') {
                picked = cursor.*;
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
