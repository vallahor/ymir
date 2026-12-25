//! A number field with step buttons, in the look of the reference Settings stepper:
//! `[−] value [+]`. The value box is a text field: Enter or the loss of the focus parses its
//! text, clamps the value and formats it again. A text that is not a number shows the invalid
//! look until the text is fixed or Escape restores it. While the field holds the focus, Up and
//! Down step the value, PageUp and PageDown move 10 steps.
//!
//! `NumberInput.new(key).value(&count).max(10).label("Count").show(ctx, @src())` draws it and
//! is true when the value changed.

const NumberInput = @This();

const std = @import("std");
const Slider = @import("slider.zig");
const Tag = @import("../content/tag.zig");
const TextField = @import("text_field.zig");
const metrics = @import("ymui").metrics;
const id_file = @import("ymui").id;
const context = @import("ymui").context;
const element = @import("ymui").element;
const event_file = @import("ymui").event;
const style_file = @import("ymui").style;

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const States = style_file.States;
const TextBuffer = TextField.TextBuffer;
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
/// The bytes of a generated part tag: the input's tag, a dot and a suffix.
const tag_bytes_max = 64;

comptime {
    // A sign, 13 digits, a point and the decimals fit the field text.
    assert(1 + 13 + 1 + decimals_max <= text_bytes_max);
    assert(@sizeOf(NumberState) <= @import("ymui").state.value_bytes_max);
}

/// Input presentation mode (spec 2.3 / #3399):
/// - `input`: direct numeric text box (+ optional steppers and quick-pick preset chips)
/// - `slider`: bounded slider (+ optional steppers and readout)
/// - `both`: bounded slider two-way synced with editable numeric text box (+ optional presets)
pub const Mode = enum(u8) { input, slider, both };

/// Maximum number of quick-pick preset chips rendered beneath a number input (spec 2.3).
pub const PRESETS_MAX: usize = 6;

pub const Direction = enum(u8) { decrease, increase };
pub const Step = *const fn (quantity: f64, direction: Direction) f64;
pub const Codec = struct {
    /// Write one line of UTF-8 and return its byte count. Null uses decimal text.
    print: *const fn (bytes: *[text_bytes_max]u8, quantity: f64) ?u8,
    /// Null lets the default decimal parser try the text.
    parse: *const fn (text: []const u8) ?f64,
};

key: Key = .none,
/// The value; `show` needs it. It lives for the frame that draws the input.
target: ?*f64 = null,
look: Look = .{},

const Look = struct {
    accessible_label: []const u8 = "",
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
    /// Presentation mode: direct numeric input, bounded slider, or both synced two-way.
    mode: Mode = .input,
    /// Optional quick-pick preset chip values (up to `PRESETS_MAX`).
    presets: []const f64 = &.{},
    /// Whether to show the `−` and `+` step buttons.
    show_steppers: bool = true,
    /// Optional width for the paired slider track when `mode` is `.slider` or `.both`.
    slider_width: ?element.Sizing = null,
};

pub fn new(key: Key) NumberInput {
    return .{ .key = key };
}

pub fn value(input: NumberInput, number: *f64) NumberInput {
    var next = input;
    next.target = number;
    return next;
}

pub fn min(input: NumberInput, number: f64) NumberInput {
    var next = input;
    next.look.min = number;
    return next;
}

pub fn max(input: NumberInput, number: f64) NumberInput {
    var next = input;
    next.look.max = number;
    return next;
}

/// The step of the buttons and the arrow keys; it is positive.
pub fn step(input: NumberInput, number: f64) NumberInput {
    var next = input;
    next.look.step = number;
    return next;
}

/// A positive step from the current value. An invalid result uses `step`.
pub fn step_at(input: NumberInput, choose: Step) NumberInput {
    var next = input;
    next.look.step_at = choose;
    return next;
}

pub fn decimals(input: NumberInput, count: u8) NumberInput {
    var next = input;
    next.look.decimals = count;
    return next;
}

/// The text form of the value: its printer and its parser.
pub fn codec(input: NumberInput, text_codec: Codec) NumberInput {
    var next = input;
    next.look.codec = text_codec;
    return next;
}

/// A muted text before the field.
pub fn prefix(input: NumberInput, text: []const u8) NumberInput {
    var next = input;
    next.look.prefix = text;
    return next;
}

/// A muted text after the field.
pub fn suffix(input: NumberInput, text: []const u8) NumberInput {
    var next = input;
    next.look.suffix = text;
    return next;
}

pub fn size(input: NumberInput, control_size: metrics.ControlSize) NumberInput {
    var next = input;
    next.look.size = control_size;
    return next;
}

/// The width of the value box.
pub fn width(input: NumberInput, sizing: element.Sizing) NumberInput {
    var next = input;
    next.look.width = sizing;
    return next;
}

/// The name of the input for assistive technology.
pub fn label(input: NumberInput, text: []const u8) NumberInput {
    var next = input;
    next.look.accessible_label = text;
    return next;
}

pub fn tag(input: NumberInput, name: []const u8) NumberInput {
    var next = input;
    next.look.tag = name;
    return next;
}

pub fn disabled(input: NumberInput, flag: bool) NumberInput {
    var next = input;
    next.look.disabled = flag;
    return next;
}

pub fn tab_index(input: NumberInput, index: u16) NumberInput {
    var next = input;
    next.look.tab_index = index;
    return next;
}

/// Selects direct numeric input (`.input`), bounded slider (`.slider`), or synced slider+input (`.both`).
pub fn mode(input: NumberInput, value_mode: Mode) NumberInput {
    var next = input;
    next.look.mode = value_mode;
    return next;
}

/// Adds up to `PRESETS_MAX` quick-pick preset chips (clamped to `[min, max]` on click).
pub fn presets(input: NumberInput, values: []const f64) NumberInput {
    var next = input;
    next.look.presets = values[0..@min(values.len, PRESETS_MAX)];
    return next;
}

/// Shows or hides the `−` and `+` step buttons (default: true).
pub fn steppers(input: NumberInput, shown: bool) NumberInput {
    var next = input;
    next.look.show_steppers = shown;
    return next;
}

/// Sets the track width of the paired slider when `mode` is `.slider` or `.both`.
pub fn slider_width(input: NumberInput, sizing: element.Sizing) NumberInput {
    var next = input;
    next.look.slider_width = sizing;
    return next;
}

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
    fn show(number: *NumberState, quantity: f64, options: Look) void {
        number.len = @intCast(format(&number.bytes, quantity, options).len);
        number.invalid = false;
    }
};

/// The text of `value` with `decimals`.
fn format(bytes: *[text_bytes_max]u8, quantity: f64, options: Look) []const u8 {
    assert(options.decimals <= decimals_max);
    assert(@abs(quantity) <= value_abs_max);
    if (options.codec) |text_codec| if (text_codec.print(bytes, quantity)) |len| {
        if (len > 0 and len <= bytes.len) {
            const text = bytes[0..len];
            const single_line = std.mem.findAny(u8, text, "\x00\r\n") == null;
            if (single_line and std.unicode.utf8ValidateSlice(text)) return text;
        }
    };
    // The comptime block proves the fit.
    return std.mem.print(bytes, "{d:.[1]}", .{ quantity, options.decimals }) catch unreachable;
}

/// The values the input takes: from `min` to `max`, rounded to `decimals`.
const Range = struct {
    min: f64,
    max: f64,
    decimals: u8,

    fn fit(range: Range, quantity: f64) f64 {
        const scale = std.math.pow(f64, 10, @floatFromInt(range.decimals));
        const rounded = @round(std.math.clamp(quantity, range.min, range.max) * scale) / scale;
        const result = std.math.clamp(rounded, range.min, range.max);
        assert(result >= range.min);
        assert(result <= range.max);
        return result;
    }

    /// The number in `text`, in the range; null for a text that is not a finite number.
    fn parse(range: Range, text: []const u8, text_codec: ?Codec) ?f64 {
        const trimmed = std.mem.trim(u8, text, " ");
        if (trimmed.len == 0) return null;
        const custom = if (text_codec) |custom_codec| custom_codec.parse(trimmed) else null;
        const quantity = (custom orelse std.fmt.parseFloat(f64, trimmed)) catch return null;
        if (!std.math.isFinite(quantity)) return null;
        return range.fit(quantity);
    }
};

fn step_value(range: Range, quantity: f64, steps: f64, options: Look) f64 {
    assert(steps != 0);
    const direction: Direction = if (steps < 0) .decrease else .increase;
    const amount = if (options.step_at) |choose| choose(quantity, direction) else options.step;
    const step_size = if (std.math.isFinite(amount) and amount > 0) amount else options.step;
    return range.fit(quantity + steps * step_size);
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
pub fn show(input: NumberInput, ctx: *Context, src: SourceLocation) Error!bool {
    const quantity = input.target orelse unreachable; // `value` sets the target.
    const options = input.look;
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
    const before = quantity.*;
    quantity.* = range.fit(quantity.*);
    const id = try ctx.make_id(src, input.key);
    const number = try ctx.state(NumberState, id, 0, .{});
    // A field without the focus follows the value; a bad text stays until it is fixed.
    if (!number.focused and !number.invalid) number.show(quantity.*, options);
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const has_presets = options.presets.len > 0;
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = options.accessible_label,
        .states = .{ .disabled = options.disabled, .invalid = number.invalid },
        .direction = if (has_presets) .column else .row,
        .align_x = .start,
        .align_y = if (has_presets) .start else .center,
        .gap = if (pixel) .sm else .none,
    });
    if (has_presets) {
        _ = try element.box_begin(ctx, @src(), .{
            .direction = .row,
            .align_y = .center,
            .gap = if (pixel) .sm else .none,
        });
    }
    // The text changed from outside the field: its caret goes to the end.
    var replaced = false;
    if (options.mode == .slider or options.mode == .both) {
        var slider_tag_buf: [tag_bytes_max]u8 = undefined;
        var s = Slider.new(.{ .text = "slider" })
            .min(options.min)
            .max(options.max)
            .step(options.step)
            .value_f64(quantity)
            .label(options.accessible_label)
            .tag(tag_with(&slider_tag_buf, options.tag, "slider"))
            .disabled(options.disabled)
            .tab_index(options.tab_index);
        if (options.slider_width) |sw| s = s.width(sw);
        if (try s.show(ctx, @src())) {
            quantity.* = range.fit(quantity.*);
            number.show(quantity.*, options);
            replaced = true;
            ctx.refresh(src);
        }
    }
    if (options.show_steppers and try step_button(ctx, .less, quantity.* <= range.min, options)) {
        quantity.* = step_value(range, quantity.*, -1, options);
        number.show(quantity.*, options);
        replaced = true;
    }
    if (options.mode == .slider) {
        try affix(ctx, @src(), options.prefix, options.disabled);
        _ = try element.label(ctx, @src(), number.text(), .{
            .role = .mono,
            .color = if (options.disabled) .faint else .strong,
            .wrap = .none,
        });
        try affix(ctx, @src(), options.suffix, options.disabled);
        number.field = .none;
        number.focused = false;
    } else {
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
                    const current = format(&scratch, quantity.*, options);
                    if (!number.invalid and std.mem.eql(u8, number.text(), current)) continue;
                } else {
                    quantity.* = step_value(range, quantity.*, steps, options);
                }
                number.show(quantity.*, options);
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
            var field_tag: [tag_bytes_max]u8 = undefined;
            const result = try TextField.new(.none).value(&buffer)
                .tag(tag_with(&field_tag, options.tag, "field"))
                .label(options.accessible_label)
                .embedded(true)
                .tab_index(options.tab_index)
                .show(ctx, @src());
            ctx.close();
            assert(buffer.len <= text_bytes_max);
            number.len = @intCast(buffer.len);
            number.field = result.id;
            const invalid_before = number.invalid;
            if (result.submitted or (number.focused and !result.focused)) {
                // Enter or the loss of the focus: the text becomes the value.
                if (range.parse(number.text(), options.codec)) |parsed| {
                    quantity.* = parsed;
                    number.show(quantity.*, options);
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
    }
    if (options.show_steppers and try step_button(ctx, .more, quantity.* >= range.max, options)) {
        quantity.* = step_value(range, quantity.*, 1, options);
        number.show(quantity.*, options);
        // The field drew before the click: the next frame shows the new text.
        ctx.refresh(src);
    }
    if (has_presets) {
        element.box_end(ctx);
        _ = try element.box_begin(ctx, @src(), .{
            .direction = .row,
            .align_y = .center,
            .gap = .xs,
        });
        for (options.presets, 0..) |preset_val, idx| {
            const fitted = range.fit(preset_val);
            var label_buf: [text_bytes_max]u8 = undefined;
            const label_txt = format(&label_buf, fitted, options);
            var ptag_buf: [tag_bytes_max]u8 = undefined;
            const ptag: []const u8 = if (options.tag.len == 0)
                ""
            else
                std.mem.print(&ptag_buf, "{s}.preset_{d}", .{ options.tag, idx }) catch "";
            const active = @abs(quantity.* - fitted) <= 1e-9;
            const res = try Tag.draw(ctx, @src(), label_txt, .{
                .key = .{ .number = idx },
                .tag = ptag,
                .tone = if (active) .accent else .neutral,
                .on = active,
                .clickable = true,
                .removable = false,
                .disabled = options.disabled,
                .tab_index = options.tab_index,
            });
            if (res.clicked) {
                quantity.* = fitted;
                number.show(quantity.*, options);
                ctx.refresh(src);
            }
        }
        element.box_end(ctx);
    }
    ctx.close();
    return quantity.* != before;
}

fn affix(ctx: *Context, src: SourceLocation, text: []const u8, off: bool) Error!void {
    if (text.len == 0) return;
    _ = try element.label(ctx, src, text, .{
        .color = if (off) .faint else .muted,
        .role = .small,
        .wrap = .none,
    });
}

fn tag_with(buffer: *[tag_bytes_max]u8, tag_text: []const u8, part: []const u8) []const u8 {
    if (tag_text.len == 0) return "";
    return std.mem.print(buffer, "{s}.{s}", .{ tag_text, part }) catch "";
}

const Side = enum(u8) { less, more };

/// A square bordered button with − or +. At its limit it is faint and not a tab stop. True on a
/// click or on Enter or Space.
fn step_button(ctx: *Context, side: Side, at_limit: bool, options: Look) Error!bool {
    const button_id = try ctx.make_id(@src(), .{ .number = @backingInt(side) });
    const off = options.disabled or at_limit;
    const hit = try element.interact(ctx, @src(), button_id, .{
        .disabled = off,
        .tab_index = options.tab_index,
    });
    const pixel = ctx.metrics.unit == .pixel;
    const side_size: element.Sizing = if (pixel)
        .{ .fixed = ctx.metrics.control_height(options.size) }
    else
        .fit;
    var part_tag: [tag_bytes_max]u8 = undefined;
    try element.box_open(ctx, button_id, .{
        .tag = tag_with(&part_tag, options.tag, switch (side) {
            .less => "less",
            .more => "more",
        }),
        .semantic = .button,
        .accessible_label = switch (side) {
            .less => "Decrease",
            .more => "Increase",
        },
        .states = hit.states(false, off),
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
        .color = if (off) .faint else if (hit.hovered) .strong else .text,
        .mods = .{ .underline = !pixel and hit.ring },
        .wrap = .none,
    });
    ctx.close();
    return hit.fired();
}
