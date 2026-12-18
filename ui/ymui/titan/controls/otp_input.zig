//! A fixed-size one-time code field. The caller owns the digits; the Context owns the caret.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const DIGITS_MAX = 12;
const PASTE_BYTES_MAX = 256;

pub const Code = struct {
    bytes: [DIGITS_MAX]u8 = @splat(0),
    len: u8 = 0,

    pub fn text(code: *const Code) []const u8 {
        assert(code.len <= DIGITS_MAX);
        return code.bytes[0..code.len];
    }

    fn erase(code: *Code, index: u8) void {
        assert(index < code.len);
        @memmove(code.bytes[index .. code.len - 1], code.bytes[index + 1 .. code.len]);
        code.len -= 1;
        code.bytes[code.len] = 0;
    }
};

pub const OtpOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    size: metrics.ControlSize = .medium,
    digits: u8 = 6,
    /// Zero means no group gap. Otherwise add a gap after each group of this many digits.
    group_size: u8 = 0,
    masked: bool = false,
};

pub const Result = struct {
    changed: bool = false,
    complete: bool = false,
    submitted: bool = false,
};
const State = struct { caret: u8 };

/// Type digits or paste a code with separators. Enter submits only a complete code.
/// The caller must keep `len` within the configured count and supply ASCII digits.
pub fn otp_input(
    ctx: *Context,
    src: SourceLocation,
    code: *Code,
    options: OtpOptions,
) Error!Result {
    assert(options.digits > 0);
    assert(options.digits <= DIGITS_MAX);
    assert(code.len <= options.digits);
    for (code.text()) |byte| assert(std.ascii.isDigit(byte));
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{ .caret = code.len });
    state.caret = @min(state.caret, code.len);
    const group = try element.interact(ctx, src, id, .{
        .tab = .field,
        .tab_index = options.tab_index,
        .disabled = options.disabled,
        .click = false,
    });
    var faces: [DIGITS_MAX]element.Interaction = undefined;
    for (faces[0..options.digits], 0..) |*face, index| {
        const child = id_file.make(id, cell_source(), .{ .number = index });
        face.* = try element.interact(ctx, src, child, .{
            .tab = null,
            .disabled = options.disabled,
        });
        if (face.clicked) state.caret = @min(code.len, @as(u8, @intCast(index)));
    }
    var next = code.*;
    const submitted = if (group.focused) edit(ctx, src, &next, state, options.digits) else false;
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = "One-time code",
        .gap = .xs,
        .height = .{ .fixed = ctx.metrics.control_height(options.size) },
    });
    defer ctx.close();
    for (faces[0..options.digits], 0..) |face, index| {
        if (options.group_size > 0 and index > 0 and index % options.group_size == 0) {
            _ = try element.box_begin(ctx, @src(), .{
                .key = .{ .number = index },
                .width = .{ .fixed = @floatFromInt(ctx.metrics.space(.md)) },
            });
            ctx.close();
        }
        const marked = @min(state.caret, options.digits - 1);
        var states = face.states(group.focused and index == marked, options.disabled);
        states.focus = states.on and group.ring;
        try draw_cell(ctx, &next, index, states, &options);
    }
    const changed = !std.mem.eql(u8, code.text(), next.text());
    code.* = next;
    return .{ .changed = changed, .complete = code.len == options.digits, .submitted = submitted };
}

fn cell_source() SourceLocation {
    return @src();
}

fn put(code: *Code, state: *State, byte: u8, count: u8) void {
    assert(state.caret <= code.len);
    assert(std.ascii.isDigit(byte));
    if (state.caret == count) return;
    code.bytes[state.caret] = byte;
    state.caret += 1;
    code.len = @max(code.len, state.caret);
}

fn edit(ctx: *Context, src: SourceLocation, code: *Code, state: *State, count: u8) bool {
    var submitted = false;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .paste => |paste| {
                const bytes = ctx.event_text(paste.text);
                for (bytes[0..@min(bytes.len, PASTE_BYTES_MAX)]) |byte| {
                    if (state.caret == count) break;
                    if (std.ascii.isDigit(byte)) put(code, state, byte, count);
                }
            },
            .key => |key| {
                if (key.mods.ctrl or key.mods.alt or key.mods.super) continue;
                if (key.mods.shift and key.code != .codepoint) continue;
                switch (key.code) {
                    .left => state.caret -|= 1,
                    .right => state.caret = @min(state.caret + 1, code.len),
                    .home => state.caret = 0,
                    .end => state.caret = code.len,
                    .backspace => if (state.caret > 0) {
                        state.caret -= 1;
                        code.erase(state.caret);
                    },
                    .delete => if (state.caret < code.len) code.erase(state.caret),
                    .enter => submitted = submitted or code.len == count,
                    .codepoint => {
                        const text = ctx.event_text(key.text);
                        if (text.len > 1 or (key.mods.shift and text.len == 0)) continue;
                        const typed = if (text.len == 1) text[0] else key.codepoint;
                        if (typed < '0' or typed > '9') continue;
                        put(code, state, @intCast(typed), count);
                    },
                    else => continue,
                }
            },
            else => continue,
        }
        ctx.handle(event, src);
    }
    return submitted;
}

fn draw_cell(
    ctx: *Context,
    code: *const Code,
    index: usize,
    states: @import("ymui").style.States,
    options: *const OtpOptions,
) Error!void {
    const id = try ctx.make_id(cell_source(), .{ .number = index });
    var look = element.resolve(ctx, .input, .none, states);
    if (ctx.metrics.unit == .cell) look.border = .none;
    if (states.on) look.look.fill = .selection;
    const width = if (ctx.metrics.unit == .cell) 3 else ctx.metrics.control_height(options.size);
    var bytes: [96]u8 = undefined;
    const tag = if (options.tag.len == 0) "" else std.mem.print(&bytes, "{s}.{d}", .{
        options.tag, index,
    }) catch "";
    try element.styled_open(ctx, id, look, .{
        .tag = tag,
        .width = .{ .fixed = width },
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ctx.close();
    const label: []const u8 = if (index >= code.len)
        "–"
    else if (options.masked)
        "•"
    else
        code.bytes[index..][0..1];
    _ = try element.label(ctx, @src(), label, .{
        .role = .mono,
        .color = if (index >= code.len and !states.disabled) .muted else look.text(),
        .mods = look.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
}
