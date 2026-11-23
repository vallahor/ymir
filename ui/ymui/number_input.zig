//! A number field with step buttons, in the look of the reference Settings stepper:
//! `[−] value [+]`. The value box is a text field: Enter or the loss of the focus parses its
//! text, clamps the value and formats it again. A text that is not a number shows the invalid
//! look until the text is fixed or Escape restores it. While the field holds the focus, Up and
//! Down step the value, PageUp and PageDown move 10 steps.

const std = @import("std");
const metrics = @import("metrics.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const event_file = @import("event.zig");
const style_file = @import("style.zig");
const text_input_file = @import("text_input.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const States = style_file.States;
const TextBuffer = text_input_file.TextBuffer;
const SourceLocation = std.lang.SourceLocation;

const assert = std.debug.assert;

/// The bytes of the field text; it lives in the widget state (at most 64 bytes in all).
pub const text_bytes_max = 32;
/// The most decimals the field shows.
pub const decimals_max = 6;
/// The largest magnitude of `min` and `max`: the formatted value then fits the field text.
pub const value_abs_max: f64 = 1e12;
/// PageUp and PageDown move this many steps.
const page_steps: f64 = 10;
/// The sizes in logical pixels at scale 1 (a line of 20); they scale with `metrics.line`.
const field_points: f32 = 64;
/// The field width in cells.
const field_columns: f32 = 6;

comptime {
    // A sign, 13 digits, a point and the decimals fit the field text.
    assert(1 + 13 + 1 + decimals_max <= text_bytes_max);
    assert(@sizeOf(NumberState) <= @import("state.zig").value_bytes_max);
}

pub const Direction = enum(u8) { decrease, increase };
pub const Step = *const fn (value: f64, direction: Direction) f64;
pub const Codec = struct {
    /// Write one line of UTF-8 and return its byte count. Null uses decimal text.
    print: *const fn (bytes: *[text_bytes_max]u8, value: f64) ?u8,
    /// Null lets the default decimal parser try the text.
    parse: *const fn (text: []const u8) ?f64,
};

pub const NumberInputOptions = struct {
    accessible_label: []const u8 = "",
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    min: f64 = 0,
    max: f64 = 100,
    step: f64 = 1,
    /// A positive step from the current value. An invalid result uses `step`.
    step_at: ?Step = null,
    decimals: u8 = 0,
    codec: ?Codec = null,
    prefix: []const u8 = "",
    suffix: []const u8 = "",
    size: metrics.ControlSize = .medium,
    /// The width of the value box; null: 64 px at scale 1, 6 columns in cells.
    width: ?element.Sizing = null,
};

/// The retained field of a number input.
const NumberState = struct {
    bytes: [text_bytes_max]u8 = undefined,
    len: u8 = 0,
    /// The text is not a number: the field shows the invalid look.
    invalid: bool = false,
    /// The field held the focus at the end of the last frame.
    focused: bool = false,
    /// The id of the field, from the last frame: its keys come before the field's own.
    field: Id = .none,

    fn text(number: *const NumberState) []const u8 {
        return number.bytes[0..number.len];
    }

    /// Show `value` and clear the invalid look.
    fn show(number: *NumberState, value: f64, options: NumberInputOptions) void {
        number.len = @intCast(format(&number.bytes, value, options).len);
        number.invalid = false;
    }
};

/// The text of `value` with `decimals`.
fn format(bytes: *[text_bytes_max]u8, value: f64, options: NumberInputOptions) []const u8 {
    assert(options.decimals <= decimals_max);
    assert(@abs(value) <= value_abs_max);
    if (options.codec) |codec| if (codec.print(bytes, value)) |len| {
        if (len > 0 and len <= bytes.len) {
            const text = bytes[0..len];
            const single_line = std.mem.findAny(u8, text, "\x00\r\n") == null;
            if (single_line and std.unicode.utf8ValidateSlice(text)) return text;
        }
    };
    // The comptime block proves the fit.
    return std.mem.print(bytes, "{d:.[1]}", .{ value, options.decimals }) catch unreachable;
}

/// The values the input takes: from `min` to `max`, rounded to `decimals`.
const Range = struct {
    min: f64,
    max: f64,
    decimals: u8,

    fn fit(range: Range, value: f64) f64 {
        const scale = std.math.pow(f64, 10, @floatFromInt(range.decimals));
        const rounded = @round(std.math.clamp(value, range.min, range.max) * scale) / scale;
        const result = std.math.clamp(rounded, range.min, range.max);
        assert(result >= range.min);
        assert(result <= range.max);
        return result;
    }

    /// The number in `text`, in the range; null for a text that is not a finite number.
    fn parse(range: Range, text: []const u8, codec: ?Codec) ?f64 {
        const trimmed = std.mem.trim(u8, text, " ");
        if (trimmed.len == 0) return null;
        const custom = if (codec) |custom_codec| custom_codec.parse(trimmed) else null;
        const value = custom orelse std.fmt.parseFloat(f64, trimmed) catch return null;
        if (!std.math.isFinite(value)) return null;
        return range.fit(value);
    }
};

fn step_value(range: Range, value: f64, steps: f64, options: NumberInputOptions) f64 {
    assert(steps != 0);
    const direction: Direction = if (steps < 0) .decrease else .increase;
    const amount = if (options.step_at) |choose| choose(value, direction) else options.step;
    const step = if (std.math.isFinite(amount) and amount > 0) amount else options.step;
    return range.fit(value + steps * step);
}

/// The step of a key in the field, or null for another key. Escape gives zero steps.
fn key_steps(key: event_file.Key) ?f64 {
    if (!key.mods.is_none()) return null;
    return switch (key.code) {
        .down => -1,
        .up => 1,
        .page_down => -page_steps,
        .page_up => page_steps,
        .escape => 0,
        else => null,
    };
}

/// A number field between a − and a + button. True when `value` changed.
pub fn number_input(
    ctx: *Context,
    src: SourceLocation,
    value: *f64,
    options: NumberInputOptions,
) Error!bool {
    assert(options.max > options.min);
    assert(std.math.isFinite(options.step) and options.step > 0);
    assert(options.decimals <= decimals_max);
    assert(@abs(options.min) <= value_abs_max);
    assert(@abs(options.max) <= value_abs_max);
    const range: Range = .{
        .min = options.min,
        .max = options.max,
        .decimals = options.decimals,
    };
    const before = value.*;
    value.* = range.fit(value.*);
    const id = try ctx.make_id(src, options.key);
    const number = try ctx.state(NumberState, id, 0, .{});
    // A field without the focus follows the value; a bad text stays until it is fixed.
    if (!number.focused and !number.invalid) number.show(value.*, options);
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = options.accessible_label,
        .states = .{ .disabled = options.disabled, .invalid = number.invalid },
        .align_y = .center,
        .gap = if (pixel) .sm else .none,
    });
    // The text changed from outside the field: its caret goes to the end.
    var replaced = false;
    if (try step_button(ctx, .less, value.* <= range.min, options)) {
        value.* = step_value(range, value.*, -1, options);
        number.show(value.*, options);
        replaced = true;
    }
    // The field's keys: the steps and Escape, before the field reads its own keys.
    if (!options.disabled and ctx.focus == number.field and number.field != .none) {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            const steps = key_steps(key) orelse continue;
            if (steps == 0) {
                // Escape restores the text of the value; with a valid text it stays for others.
                var scratch: [text_bytes_max]u8 = undefined;
                const current = format(&scratch, value.*, options);
                if (!number.invalid and std.mem.eql(u8, number.text(), current)) continue;
            } else {
                value.* = step_value(range, value.*, steps, options);
            }
            number.show(value.*, options);
            replaced = true;
            ctx.handle(event, src);
        }
    }
    try affix(ctx, @src(), options.prefix, options.disabled);
    const field_states: States = .{
        .focus = ctx.focus == number.field and number.field != .none,
        .invalid = number.invalid,
        .disabled = options.disabled,
    };
    var look = element.resolve(ctx, .input, .xs, field_states);
    if (!pixel) {
        // A cell border takes a row above and below: the field keeps one line, and a bad
        // text shows as a danger fill.
        look.border = .none;
        if (number.invalid) look.look.fill = .danger;
    }
    const field_box = try ctx.make_id(@src(), .none);
    try element.styled_open(ctx, field_box, look, .{
        .width = options.width orelse .{
            .fixed = if (pixel) field_points * scale else field_columns,
        },
        .height = if (pixel) .{ .fixed = ctx.metrics.control_height(options.size) } else .fit,
        .padding_x = if (pixel) .text_pad else .none,
        .align_y = .center,
        .overlay_border = true,
    });
    if (options.disabled) {
        // A disabled field is a text: no tab stop, no events.
        _ = try element.label(ctx, @src(), number.text(), .{ .color = .faint, .wrap = .none });
        ctx.close();
        number.field = .none;
        number.focused = false;
    } else {
        var buffer: TextBuffer = .init(&number.bytes);
        buffer.len = number.len;
        if (replaced) buffer.caret_to = buffer.len;
        const result = try text_input_file.text_input(ctx, @src(), &buffer, .{
            .accessible_label = options.accessible_label,
            .embedded = true,
            .tab_index = options.tab_index,
        });
        ctx.close();
        assert(buffer.len <= text_bytes_max);
        number.len = @intCast(buffer.len);
        number.field = result.id;
        const invalid_before = number.invalid;
        if (result.submitted or (number.focused and !result.focused)) {
            // Enter or the loss of the focus: the text becomes the value.
            if (range.parse(number.text(), options.codec)) |parsed| {
                value.* = parsed;
                number.show(value.*, options);
            } else {
                number.invalid = true;
            }
            // The field drew the typed text: the next frame shows the result.
            ctx.refresh(src);
        } else if (result.changed and number.invalid) {
            number.invalid = range.parse(number.text(), options.codec) == null;
        }
        if (number.invalid != invalid_before) ctx.refresh(src);
        number.focused = result.focused;
    }
    try affix(ctx, @src(), options.suffix, options.disabled);
    if (try step_button(ctx, .more, value.* >= range.max, options)) {
        value.* = step_value(range, value.*, 1, options);
        number.show(value.*, options);
        // The field drew before the click: the next frame shows the new text.
        ctx.refresh(src);
    }
    ctx.close();
    return value.* != before;
}

fn affix(ctx: *Context, src: SourceLocation, text: []const u8, disabled: bool) Error!void {
    if (text.len == 0) return;
    _ = try element.label(ctx, src, text, .{
        .color = if (disabled) .faint else .muted,
        .role = .small,
        .wrap = .none,
    });
}

const Side = enum(u8) { less, more };

/// A square bordered button with − or +. At its limit it is faint and not a tab stop. True on a
/// click or on Enter or Space.
fn step_button(ctx: *Context, side: Side, at_limit: bool, options: NumberInputOptions) Error!bool {
    const button_id = try ctx.make_id(@src(), .{ .number = @backingInt(side) });
    const disabled = options.disabled or at_limit;
    const hit = try element.interact(ctx, @src(), button_id, .{
        .disabled = disabled,
        .tab_index = options.tab_index,
    });
    const pixel = ctx.metrics.unit == .pixel;
    const side_size: element.Sizing = if (pixel)
        .{ .fixed = ctx.metrics.control_height(options.size) }
    else
        .fit;
    try element.box_open(ctx, button_id, .{
        .semantic = .button,
        .accessible_label = switch (side) {
            .less => "Decrease",
            .more => "Increase",
        },
        .states = hit.states(false, disabled),
        .width = side_size,
        .height = side_size,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
        .fill = if (pixel and (hit.hovered or hit.pressed)) .selection else .none,
        .border = if (pixel) if (hit.ring) .focus else .thin else .none,
        .border_color = if (hit.ring) .focus else .border,
        .radius = .group,
    });
    const glyph = switch (side) {
        .less => if (pixel) "−" else "[−]",
        .more => if (pixel) "+" else "[+]",
    };
    _ = try element.label(ctx, @src(), glyph, .{
        .color = if (disabled) .faint else if (hit.hovered) .strong else .text,
        .mods = .{ .underline = !pixel and hit.ring },
        .wrap = .none,
    });
    ctx.close();
    return hit.fired();
}
