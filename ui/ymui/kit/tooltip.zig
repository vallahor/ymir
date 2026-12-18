//! A window shows one hoverable tooltip. Resolve requests after building the page so the
//! last hovered control wins and the delay arms only one wake on the renderer clock.
//! Moving the pointer from the trigger into the tooltip keeps it open; leaving closes it
//! after `CLOSE_MS`.
const std = @import("std");
const command = @import("../command.zig");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const event = @import("../event.zig");
const id_file = @import("../id.zig");
const metrics = @import("../metrics.zig");
const wrap = @import("../text_wrap.zig");

const Id = id_file.Id;
const Context = context.Context;
const Error = context.Error;
const Rect = metrics.Rect;
const div = elements.div;

pub const COLD_MS: u64 = 500;
pub const WARM_MS: u64 = 300;
pub const CLOSE_MS: u64 = 150;
const LINES_MAX = 20;
const TEXT_BYTES_MAX = 1024;

pub const Side = enum { above, below, beside };
pub const Appearance = enum { standard, subtle };
pub const Notation = enum { mac, named };
const NATIVE_NOTATION: Notation = if (@import("builtin").os.tag == .macos) .mac else .named;

pub const Shortcut = struct {
    code: event.KeyCode = .codepoint,
    codepoint: u21 = 0,
    mods: event.Modifiers = .none,

    // The longest named chord is "Ctrl+Alt+Shift+Win+Backspace" (27 bytes).
    pub const BYTES_MAX = 32;

    /// Format a chord in the reference's platform notation. The result borrows out.
    pub fn display(shortcut: Shortcut, notation: Notation, out: *[BYTES_MAX]u8) []const u8 {
        const symbols = notation == .mac;
        var letter: [4]u8 = undefined;
        const key = switch (shortcut.code) {
            .codepoint => key: {
                if (shortcut.codepoint == ' ') break :key "Space";
                if (shortcut.codepoint < ' ') return "";
                const point = if (shortcut.codepoint >= 'a' and shortcut.codepoint <= 'z')
                    shortcut.codepoint - ('a' - 'A')
                else
                    shortcut.codepoint;
                const count = std.unicode.utf8Encode(point, &letter) catch return "";
                break :key letter[0..count];
            },
            .enter => if (symbols) "⏎" else "Enter",
            .escape => if (symbols) "⎋" else "Esc",
            .backspace => if (symbols) "⌫" else "Backspace",
            .delete => if (symbols) "⌫" else "Delete",
            .left => if (symbols) "←" else "Left",
            .right => if (symbols) "→" else "Right",
            .up => if (symbols) "↑" else "Up",
            .down => if (symbols) "↓" else "Down",
            .tab => "Tab",
            .insert => "Insert",
            .home => "Home",
            .end => "End",
            .page_up => "Page Up",
            .page_down => "Page Down",
            .f1, .f2, .f3, .f4, .f5, .f6 => function_key(shortcut.code, &letter),
            .f7, .f8, .f9, .f10, .f11, .f12 => function_key(shortcut.code, &letter),
        };
        return std.mem.print(out, "{s}{s}{s}{s}{s}", .{
            if (!shortcut.mods.ctrl) "" else if (symbols) "⌃" else "Ctrl+",
            if (!shortcut.mods.alt) "" else if (symbols) "⌥" else "Alt+",
            if (!shortcut.mods.shift) "" else if (symbols) "⇧" else "Shift+",
            if (!shortcut.mods.super) "" else if (symbols) "⌘" else "Win+",
            key,
        }) catch unreachable;
    }

    fn function_key(code: event.KeyCode, out: *[4]u8) []const u8 {
        const number = @backingInt(code) - @backingInt(event.KeyCode.f1) + 1;
        return std.mem.print(out, "F{d}", .{number}) catch unreachable;
    }
};

pub const Options = struct {
    side: Side = .below,
    appearance: Appearance = .standard,
    shortcut: ?Shortcut = null,
    notation: Notation = NATIVE_NOTATION,
};

pub const Request = struct {
    appearance: Appearance,
    owner: Id,
    box: Rect,
    text: event.Span,
    side: Side,
    shortcut: ?Shortcut = null,
    notation: Notation = NATIVE_NOTATION,
};

const Phase = enum { idle, waiting, visible, closing, muted };

pub const State = struct {
    owner: Id = .none,
    phase: Phase = .idle,
    deadline_ms: u64 = 0,
    close_deadline_ms: u64 = 0,
    tip_box: Rect = .{},
    owner_box: Rect = .{},
    appearance: Appearance = .standard,
    side: Side = .below,
    shortcut: ?Shortcut = null,
    notation: Notation = NATIVE_NOTATION,
    text_bytes: [TEXT_BYTES_MAX]u8 = undefined,
    text_len: u16 = 0,

    fn text(state: *const State) []const u8 {
        return state.text_bytes[0..state.text_len];
    }

    fn save(state: *State, ask: Request, bytes: []const u8) void {
        const len: usize = @min(bytes.len, TEXT_BYTES_MAX);
        @memcpy(state.text_bytes[0..len], bytes[0..len]);
        state.text_len = @intCast(len);
        state.owner_box = ask.box;
        state.appearance = ask.appearance;
        state.side = ask.side;
        state.shortcut = ask.shortcut;
        state.notation = ask.notation;
    }

    fn request(state: *const State) Request {
        return .{
            .appearance = state.appearance,
            .owner = state.owner,
            .box = state.owner_box,
            .text = .empty,
            .side = state.side,
            .shortcut = state.shortcut,
            .notation = state.notation,
        };
    }
};

/// The hint of one control, chained: `Tooltip.new(id).text("Copy").side(.above).show(ctx)`.
/// The window shows the last hint that `show` asks for on a hovered owner.
pub const Tooltip = struct {
    owner: Id,
    bytes: []const u8 = "",
    options: Options = .{},

    pub fn new(owner: Id) Tooltip {
        return .{ .owner = owner };
    }

    /// The hint; `\n` starts a line. It need not outlive `show`.
    pub fn text(tip: Tooltip, bytes: []const u8) Tooltip {
        var next = tip;
        next.bytes = bytes;
        return next;
    }

    pub fn side(tip: Tooltip, value: Side) Tooltip {
        var next = tip;
        next.options.side = value;
        return next;
    }

    pub fn appearance(tip: Tooltip, value: Appearance) Tooltip {
        var next = tip;
        next.options.appearance = value;
        return next;
    }

    /// A display-only shortcut beside the hint. The caller still handles the key.
    pub fn shortcut(tip: Tooltip, value: Shortcut) Tooltip {
        var next = tip;
        next.options.shortcut = value;
        return next;
    }

    pub fn notation(tip: Tooltip, value: Notation) Tooltip {
        var next = tip;
        next.options.notation = value;
        return next;
    }

    /// All the options at once, as an element keeps them until its owner has an id.
    pub fn with(tip: Tooltip, options: Options) Tooltip {
        var next = tip;
        next.options = options;
        return next;
    }

    /// Call while building the control.
    pub fn show(tip: Tooltip, ctx: *Context) Error!void {
        if (!ctx.support_hover or tip.bytes.len == 0) return;
        const target = ctx.target_of(tip.owner) orelse {
            ctx.note_unprobed_mount(tip.owner);
            return;
        };
        if (!ctx.hovered(target)) return;
        ctx.tooltip_request = .{
            .appearance = tip.options.appearance,
            .owner = tip.owner,
            .box = target.box,
            .text = try ctx.add_text(tip.bytes),
            .side = tip.options.side,
            .shortcut = tip.options.shortcut,
            .notation = tip.options.notation,
        };
    }
};

fn pointer_on_tip(ctx: *Context, state: *const State) bool {
    if (!ctx.support_hover or !ctx.window_focused) return false;
    if (state.tip_box.width <= 0 or state.tip_box.height <= 0) return false;
    if (!ctx.pointer_in(state.tip_box)) return false;
    return ctx.pointer_match(.{
        .id = .none,
        .box = state.tip_box,
        .layer = .tooltip,
    }) == .yes;
}

pub fn clear_state(state: *State) void {
    state.owner = .none;
    state.phase = .idle;
    state.deadline_ms = 0;
    state.close_deadline_ms = 0;
    state.tip_box = .{};
}

pub fn finish(ctx: *Context) Error!void {
    const state = &ctx.tooltip_state;
    const ask = ctx.tooltip_request orelse {
        if (state.phase == .closing and ctx.now_ms >= state.close_deadline_ms) {
            state.owner = .none;
            state.phase = .idle;
            state.close_deadline_ms = 0;
            state.tip_box = .{};
            return;
        }
        if (ctx.pointer_focus.items.len != 0) {
            clear_state(state);
            return;
        }
        switch (state.phase) {
            .idle => return,
            .waiting => {
                clear_state(state);
                return;
            },
            .muted => {
                state.owner = .none;
                state.phase = .idle;
                return;
            },
            .visible, .closing => {
                if (!ctx.ids.contains(state.owner)) {
                    clear_state(state);
                    return;
                }
                if (pointer_on_tip(ctx, state)) {
                    state.phase = .visible;
                    state.close_deadline_ms = 0;
                    state.tip_box = try draw(ctx, state.request(), state.text());
                    return;
                }
                if (state.phase == .visible) {
                    state.phase = .closing;
                    state.close_deadline_ms = ctx.now_ms +| CLOSE_MS;
                    state.deadline_ms = ctx.now_ms +| WARM_MS;
                }
                if (ctx.now_ms < state.close_deadline_ms) {
                    ctx.wake_at(state.close_deadline_ms, @src());
                    state.tip_box = try draw(ctx, state.request(), state.text());
                    return;
                }
                state.owner = .none;
                state.phase = .idle;
                state.close_deadline_ms = 0;
                state.tip_box = .{};
                return;
            },
        }
    };
    if (state.phase == .closing and ctx.now_ms >= state.close_deadline_ms) {
        state.owner = .none;
        state.phase = .idle;
        state.close_deadline_ms = 0;
        state.tip_box = .{};
    }
    // Keep a hoverable tooltip open when the pointer moves onto it over another trigger.
    if ((state.phase == .visible or state.phase == .closing) and
        ask.owner != state.owner and
        ctx.pointer_focus.items.len == 0 and
        ctx.ids.contains(state.owner) and
        pointer_on_tip(ctx, state))
    {
        state.phase = .visible;
        state.close_deadline_ms = 0;
        state.tip_box = try draw(ctx, state.request(), state.text());
        return;
    }
    if (ask.owner != state.owner) {
        const warm = switch (state.phase) {
            .visible, .closing => true,
            .idle => ctx.now_ms < state.deadline_ms,
            .waiting, .muted => false,
        };
        state.owner = ask.owner;
        state.phase = if (warm) .visible else .waiting;
        state.deadline_ms = ctx.now_ms +| COLD_MS;
        state.close_deadline_ms = 0;
    } else if (state.phase == .closing) {
        state.phase = .visible;
        state.close_deadline_ms = 0;
    }
    if (ctx.pointer_focus.items.len != 0) {
        state.phase = .muted;
        state.deadline_ms = 0;
        state.close_deadline_ms = 0;
        state.tip_box = .{};
    }
    switch (state.phase) {
        .idle, .closing => unreachable,
        .muted => return,
        .waiting => if (ctx.now_ms < state.deadline_ms) {
            ctx.wake_at(state.deadline_ms, @src());
            return;
        },
        .visible => {},
    }
    state.phase = .visible;
    const bytes = ctx.event_text(ask.text);
    state.save(ask, bytes);
    state.tip_box = try draw(ctx, ask, bytes);
}

fn draw(ctx: *Context, ask: Request, bytes: []const u8) Error!Rect {
    const window = ctx.metrics.size;
    const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const pad: f32 = @floatFromInt(element.box_padding(&ctx.metrics, .md, .thin));
    const subtle = ask.appearance == .subtle and ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const pad_y: f32 = if (subtle)
        @round(3 * scale)
    else
        @floatFromInt(element.box_padding(&ctx.metrics, .tab_gap, .thin));
    const available = @min(28 * ctx.metrics.line, window.width - 2 * gap) - 2 * pad;
    if (available <= 0) return .{};
    var binding: [Shortcut.BYTES_MAX]u8 = undefined;
    const shortcut = if (ask.shortcut) |key| key.display(ask.notation, &binding) else "";
    const binding_gap = ctx.metrics.gap(.lg);
    const binding_width = if (shortcut.len > 0)
        @ceil(ctx.label_size(.{ .role = .small }, shortcut).width) + binding_gap
    else
        0;
    // On a narrow frame keep the hint legible even when the shortcut does not fit.
    const show_binding = if (binding_width > 0)
        available - binding_width >= 3 * ctx.metrics.line
    else
        false;
    const reserved = if (show_binding) binding_width else 0;
    const limit = available - reserved;
    var buffer: [LINES_MAX]wrap.Piece = undefined;
    var scratch: std.heap.FixedBufferAllocator = .init(std.mem.asBytes(&buffer));
    const arena = scratch.allocator();
    var lines = std.ArrayList(wrap.Piece).initCapacity(arena, LINES_MAX) catch unreachable;
    var start: u32 = 0;
    var chunks = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.items.len < LINES_MAX) {
        const chunk = chunks.next() orelse break;
        const run: wrap.Run = .{ .start = start, .len = @intCast(chunk.len), .role = .small };
        // The fixed buffer keeps exactly the first LINES_MAX lines of a longer hint.
        wrap.wrap(arena, ctx.measure.?, bytes, &.{run}, limit, &lines) catch break;
        start +|= run.len +| 1;
    }
    var width: f32 = 0;
    var height: f32 = 2 * pad_y;
    for (lines.items, 0..) |line, i| {
        const size = ctx.text_size(.small, bytes[line.start..line.end]);
        if (height + size.height > window.height - 2 * gap) {
            lines.shrinkRetainingCapacity(i);
            break;
        }
        width = @max(width, size.width);
        height += size.height;
    }
    if (lines.items.len == 0) return .{};
    width = @min(limit, if (show_binding) @ceil(width) else width) + reserved + 2 * pad;
    const beside = ctx.metrics.gap(.lg);
    const right = ask.box.x + ask.box.width + beside;
    const below = ask.box.y + ask.box.height + gap;
    const above = ask.box.y - gap - height;
    const room_above = ask.box.y - 2 * gap;
    const room_below = window.height - gap - below;
    const use_above = switch (ask.side) {
        .beside => false,
        .above => room_above >= height or room_above >= room_below,
        .below => room_below < height and room_above > room_below,
    };
    const x = switch (ask.side) {
        .above, .below => ask.box.center().x - width / 2,
        .beside => if (right + width <= window.width - gap)
            right
        else
            ask.box.x - beside - width,
    };
    const y = if (ask.side == .beside)
        ask.box.center().y - height / 2
    else if (use_above)
        above
    else
        below;
    const ox = @max(gap, @min(x, window.width - width - gap));
    const oy = @max(gap, @min(y, window.height - height - gap));

    var tree = elements.open(ctx);
    defer tree.close();
    // This float is paint only: unlike a menu it must not occlude its own owner.
    var card = div()
        .at(@src())
        .anchored()
        .left(ox)
        .top(oy)
        .layer(.tooltip)
        .pointer_passthrough()
        .w(.{ .fixed = width })
        .bg(if (subtle) .background else .bubble)
        .border(.thin)
        .border_color(.border_focus)
        .rounded(.chip);
    if (show_binding) {
        card = card.flex_row().items_center().gap(.lg);
    } else {
        card = card.flex_col();
    }
    if (subtle) {
        card = card.pad_exact(pad_y, pad, pad_y, pad);
    } else {
        card = card.px(.md).py(.tab_gap);
    }
    const color: command.ColorToken = if (subtle) .text else .strong;
    if (show_binding) {
        var col = div().w(.grow).flex_col();
        for (lines.items, 0..) |line, i| {
            col = col.child(elements.text(bytes[line.start..line.end])
                .key(i)
                .text_role(.small)
                .text_color(color)
                .whitespace_nowrap());
        }
        card = card
            .child(col)
            .child(elements.text(shortcut)
            .text_role(.small)
            .text_color(.muted)
            .whitespace_nowrap());
    } else {
        for (lines.items, 0..) |line, i| {
            card = card.child(elements.text(bytes[line.start..line.end])
                .key(i)
                .text_role(.small)
                .text_color(color)
                .whitespace_nowrap());
        }
    }
    try tree.lower(ctx, card);
    return .{ .x = ox, .y = oy, .width = width, .height = height };
}

// reference: src/ymui/tooltip_test.odin:83 (muted after a click; anchor flip and snap at :94)
test "ymui tooltip: real commands bound and flip all sides, then a press mutes the owner" {
    const testing = std.testing;
    const frame_run = @import("../renderer.zig").run_frame;
    const Screen = struct {
        side: Side,
        x: element.Align = .center,
        y: element.Align = .center,
        hint: []const u8 = "Tip\nTwo",
        height: f32 = 120,

        pub fn run(screen: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{
                .width = .grow,
                .height = .grow,
                .align_x = screen.x,
                .align_y = screen.y,
            });
            defer element.box_end(ctx);
            const id = try element.box_begin(ctx, @src(), .{
                .tag = "owner",
                .width = .{ .fixed = 30 },
                .height = .{ .fixed = 20 },
            });
            defer element.box_end(ctx);
            try Tooltip.new(id).text(screen.hint).side(screen.side).show(ctx);
        }
    };
    const long_hint: [800]u8 = @splat('w');
    const many_lines =
        "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n13\n14\n15\n16\n17\n18\n19\n20\n21";
    const cases = [_]Screen{
        .{ .side = .below },
        .{ .side = .above },
        .{ .side = .beside },
        .{ .side = .beside, .x = .end },
        .{ .side = .above, .x = .start, .y = .start },
        .{ .side = .below, .hint = &long_hint },
        .{ .side = .above, .hint = many_lines, .height = 700 },
    };
    for (cases) |screen| {
        const ctx = try Context.create(testing.allocator, .{});
        defer ctx.destroy(testing.allocator);
        const size: metrics.Size = .{ .width = 800, .height = screen.height };
        var t: @import("../testing.zig").Testing = .init(testing.allocator, .pixels(size, 1));
        defer t.deinit();
        t.frame_ms = 0;
        _ = try frame_run(ctx, &t, screen);
        try t.move_to(ctx, "owner");
        const waiting = try frame_run(ctx, &t, screen);
        try testing.expectEqual(500, waiting.wake_at_ms.?);
        t.clock_ms = 499;
        const cold = try frame_run(ctx, &t, screen);
        try testing.expectEqual(0, cold.commands.len);
        t.clock_ms = 500;
        const frame = try frame_run(ctx, &t, screen);
        const theme = &ctx.options.theme;
        const owner = ctx.box_of(ctx.find_tag("owner").?).?;
        var box: Rect = undefined;
        var edges: u32 = 0;
        var fills: u32 = 0;
        var labels: u32 = 0;
        for (frame.commands) |cmd| switch (cmd.kind) {
            .rectangle => |rect| {
                try testing.expectEqual(theme.rgba(.bubble), rect.color);
                try testing.expectEqual(4, rect.radius);
                box = cmd.box;
                fills += 1;
            },
            .border => |edge| {
                try testing.expectEqual(theme.rgba(.border_focus), edge.color);
                try testing.expectEqual(1, edge.width.left);
                edges += 1;
            },
            .text => |ink| {
                try testing.expectEqual(1, fills);
                try testing.expectEqual(theme.rgba(.strong), ink.color);
                const role = frame.user_data(&cmd).?.role;
                try testing.expectEqual(metrics.TextRole.small, role);
                try testing.expectEqual(box.x + 8, cmd.box.x);
                const row: f32 = @floatFromInt(labels);
                try testing.expectEqual(box.y + 3 + row * 14, cmd.box.y);
                labels += 1;
            },
            else => return error.UnexpectedTooltipCommand,
        };
        try testing.expectEqual(1, fills);
        try testing.expectEqual(1, edges);
        try testing.expect(box.x >= 4 and box.x + box.width <= 796);
        try testing.expect(box.y >= 4 and box.y + box.height <= size.height - 4);
        if (screen.hint.len <= 7) {
            try testing.expectEqual(2, labels);
            try testing.expectEqual(34, box.height);
            try testing.expectEqual(37, box.width);
            switch (screen.side) {
                .above, .below => {
                    if (screen.x == .start) try testing.expectEqual(4, box.x);
                    if (screen.side == .below or screen.y == .start) {
                        try testing.expectEqual(owner.y + owner.height + 4, box.y);
                    } else try testing.expectEqual(owner.y - 4 - box.height, box.y);
                },
                .beside => {
                    try testing.expectEqual(owner.center().y, box.center().y);
                    if (screen.x == .end) {
                        try testing.expectEqual(owner.x - 12 - box.width, box.x);
                    } else try testing.expectEqual(owner.x + owner.width + 12, box.x);
                },
            }
        } else if (screen.height == 700) {
            try testing.expectEqual(20, labels);
            try testing.expectEqual(286, box.height);
        } else {
            try testing.expect(labels > 2);
            try testing.expect(box.width <= 560);
        }
        if (screen.side == .below and screen.hint.len <= 7) {
            for ([_]u64{ 299, 300 }) |elapsed| {
                try t.push(.{ .motion = .{ .position = .{ .x = 0, .y = 0 } } });
                _ = try frame_run(ctx, &t, screen);
                t.clock_ms += elapsed;
                try t.move_to(ctx, "owner");
                const resumed = try frame_run(ctx, &t, screen);
                if (elapsed == 299) {
                    try testing.expectEqual(null, resumed.wake_at_ms);
                    try testing.expect(resumed.commands.len != 0);
                } else {
                    try testing.expectEqual(t.clock_ms + COLD_MS, resumed.wake_at_ms.?);
                    try testing.expectEqual(0, resumed.commands.len);
                }
            }
        }
        try t.click(owner.center());
        const muted = try frame_run(ctx, &t, screen);
        try testing.expectEqual(0, muted.commands.len);
        try testing.expectEqual(null, muted.wake_at_ms);
    }
}

test "ymui tooltip: shortcut text uses the reference's platform notation" {
    const testing = std.testing;
    var buffer: [Shortcut.BYTES_MAX]u8 = undefined;
    const chord: Shortcut = .{
        .codepoint = 'k',
        .mods = .{ .ctrl = true, .alt = true, .shift = true, .super = true },
    };
    try testing.expectEqualStrings("⌃⌥⇧⌘K", chord.display(.mac, &buffer));
    try testing.expectEqualStrings("Ctrl+Alt+Shift+Win+K", chord.display(.named, &buffer));
    const arrow: Shortcut = .{ .code = .left, .mods = .{ .alt = true } };
    try testing.expectEqualStrings("⌥←", arrow.display(.mac, &buffer));
    try testing.expectEqualStrings("Alt+Left", arrow.display(.named, &buffer));
    const function: Shortcut = .{ .code = .f12, .mods = .{ .shift = true } };
    try testing.expectEqualStrings("Shift+F12", function.display(.named, &buffer));
    const invalid: Shortcut = .{ .codepoint = 0xd800 };
    try testing.expectEqualStrings("", invalid.display(.mac, &buffer));
}

// no reference test: src/ymui/tooltip_test.odin tests delay, mute, anchor and keys only;
//   git grep -i shortcut a0301b53d -- src/ymui/tooltip_test.odin finds none.
test "ymui tooltip: a muted shortcut stays beside the hint at both densities" {
    const testing = std.testing;
    const frame_run = @import("../renderer.zig").run_frame;
    const Screen = struct {
        hint: []const u8,

        pub fn run(screen: @This(), ctx: *Context) Error!void {
            const id = try element.box_begin(ctx, @src(), .{
                .tag = "owner",
                .width = .{ .fixed = 30 },
                .height = .{ .fixed = 20 },
            });
            defer ctx.close();
            try Tooltip.new(id)
                .text(screen.hint)
                .shortcut(.{ .codepoint = 'c', .mods = .{ .super = true } })
                .notation(.mac)
                .show(ctx);
        }
    };
    const cases = [_]struct { width: f32, hint: []const u8, show_shortcut: bool }{
        .{ .width = 320, .hint = "Copy selection", .show_shortcut = true },
        .{ .width = 320, .hint = "Copy selection\nFrom this pane", .show_shortcut = true },
        .{ .width = 74, .hint = "Copy", .show_shortcut = false },
    };
    for ([_]f32{ 1, 2 }) |density| for (cases) |case| {
        const ctx = try Context.create(testing.allocator, .{});
        defer ctx.destroy(testing.allocator);
        const gpa = testing.allocator;
        const Metrics = metrics.Metrics;
        const size: metrics.Size = .{ .width = case.width, .height = 120 };
        var t: @import("../testing.zig").Testing = .init(gpa, Metrics.pixels(size, 1)
            .with_density(density));
        defer t.deinit();
        const screen: Screen = .{ .hint = case.hint };
        _ = try frame_run(ctx, &t, screen);
        try t.move_to(ctx, "owner");
        const waiting = try frame_run(ctx, &t, screen);
        t.clock_ms = waiting.wake_at_ms.?;
        const frame = try frame_run(ctx, &t, screen);
        const theme = &ctx.options.theme;
        var card: ?Rect = null;
        var first: ?Rect = null;
        var second: ?Rect = null;
        var binding: ?Rect = null;
        for (frame.commands) |cmd| switch (cmd.kind) {
            .rectangle => card = cmd.box,
            .text => |ink| {
                const bytes = frame.bytes(ink.text);
                if (std.mem.eql(u8, bytes, "⌘C")) {
                    try testing.expectEqual(theme.rgba(.muted), ink.color);
                    binding = cmd.box;
                } else if (std.mem.eql(u8, bytes, "From this pane")) {
                    second = cmd.box;
                } else {
                    const end = std.mem.findScalar(u8, case.hint, '\n') orelse case.hint.len;
                    try testing.expectEqualStrings(case.hint[0..end], bytes);
                    try testing.expectEqual(theme.rgba(.strong), ink.color);
                    first = cmd.box;
                }
            },
            .border => {},
            else => return error.UnexpectedTooltipCommand,
        };
        const bubble = card orelse return error.MissingTooltip;
        const label = first orelse return error.MissingTooltipLabel;
        try testing.expect(bubble.x + bubble.width <= case.width - frame.metrics.gap(.sm));
        try testing.expectEqual(case.show_shortcut, binding != null);
        if (binding) |key| {
            try testing.expect(key.x >= label.x + label.width + frame.metrics.gap(.lg));
            const pad: f32 = @floatFromInt(element.box_padding(&frame.metrics, .md, .thin));
            try testing.expect(key.x + key.width <= bubble.x + bubble.width - pad);
            if (second) |line| {
                try testing.expect(line.y > label.y);
                try testing.expect(key.x >= line.x + line.width + frame.metrics.gap(.lg));
                try testing.expectEqual((label.center().y + line.center().y) / 2, key.center().y);
            } else try testing.expectEqual(label.center().y, key.center().y);
        }
    };
}
