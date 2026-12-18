//! Deferred layers: a toast, a menu or a modal is declared next to its opener, where its state
//! lives, and draws after the page, in the order of the layers' priority (Levi floats it with
//! the layer's z). Its box occludes the layers under it from the next frame: nothing there
//! takes hover, clicks or the wheel. A modal is a trap for Tab and can have a backdrop that
//! covers the whole frame.

const std = @import("std");
const layout_types = @import("layout_types.zig");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const element = @import("element.zig");
const id_file = @import("id.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;

const assert = std.debug.assert;

/// The layers from the page up. A higher layer draws later and occludes the lower ones.
pub const Layer = enum(u8) {
    page,
    /// Notifications: over the page, under the menus that a user opened.
    toast,
    /// Menus, dropdowns and popovers.
    menu,
    /// Modal cards: over the menus.
    modal,
    /// Over everything.
    tooltip,
    drag_preview,

    pub fn z(layer: Layer) i16 {
        return switch (layer) {
            .page => 0,
            .toast => 5,
            .menu => 10,
            .modal => 20,
            .tooltip => 30,
            .drag_preview => 40,
        };
    }
};

/// Where a layer's card goes: on the frame (the first five), or next to its opener (the box
/// open around `Overlay.begin`).
pub const Placement = enum(u8) {
    center,
    top,
    bottom,
    top_right,
    bottom_right,
    below,
    below_right,
    above,
    parent_bottom,
};

/// A layer's card, chained: `Overlay.new().placement(.below).card(.{ ... }).begin(ctx, @src())`,
/// then the card's elements, then `Overlay.end(ctx)`. `begin` returns the card's id.
pub const Overlay = struct {
    /// The settings. A caller that places the card from measured boxes may set
    /// `spec.origin` and `spec.card` after the chain.
    spec: Spec = .{},

    pub fn new() Overlay {
        return .{};
    }

    /// The priority; the default is `.menu`.
    pub fn layer(overlay: Overlay, value: Layer) Overlay {
        var next = overlay;
        next.spec.layer = value;
        return next;
    }

    pub fn placement(overlay: Overlay, value: Placement) Overlay {
        var next = overlay;
        next.spec.placement = value;
        return next;
    }

    /// A dim box over the whole frame under the card; it occludes the whole page.
    pub fn backdrop(overlay: Overlay) Overlay {
        var next = overlay;
        next.spec.backdrop = true;
        return next;
    }

    /// Absolute origin of a floating card, for popovers tied to a text caret.
    pub fn origin(overlay: Overlay, value: ?metrics.Point) Overlay {
        var next = overlay;
        next.spec.origin = value;
        return next;
    }

    pub fn occlusion(overlay: Overlay, value: context.Occlusion) Overlay {
        var next = overlay;
        next.spec.occlusion = value;
        return next;
    }

    pub fn shadow(overlay: Overlay, value: bool) Overlay {
        var next = overlay;
        next.spec.shadow = value;
        return next;
    }

    pub fn trap(overlay: Overlay, value: bool) Overlay {
        var next = overlay;
        next.spec.trap = value;
        return next;
    }

    /// The card: its key, tag, direction, padding and look.
    pub fn card(overlay: Overlay, value: element.BoxOptions) Overlay {
        var next = overlay;
        next.spec.card = value;
        return next;
    }

    /// Opens the layer; the elements until `end` are in its card. Returns the card's id.
    pub fn begin(overlay: Overlay, ctx: *Context, src: SourceLocation) Error!Id {
        var spec = overlay.spec;
        if (spec.layer == .menu) ctx.menu_open_now = true;
        if (spec.layer == .menu and ctx.layer == .modal) spec.layer = .tooltip;
        return open_layer(ctx, src, spec);
    }

    pub fn end(ctx: *Context) void {
        ctx.layer_pop();
    }
};

pub const Spec = struct {
    layer: Layer = .menu,
    placement: Placement = .below,
    /// A dim box over the whole frame under the card; it occludes the whole page.
    backdrop: bool = false,
    /// Absolute origin of a floating card, for popovers tied to a text caret.
    origin: ?@import("metrics.zig").Point = null,
    occlusion: context.Occlusion = .block,
    /// Null selects a shadow for menu and modal cards.
    shadow: ?bool = null,
    /// Tab stays in the layer; null: a modal traps, the others do not.
    trap: ?bool = null,
    /// The card: its key, tag, direction, padding and look.
    card: element.BoxOptions = .{
        .direction = .column,
        .padding = .menu_hover_inset,
        .fill = .raised,
        .border = .thin,
        .border_color = .border_focus,
        .radius = .card,
    },
};

fn attach_points(placement: Placement) layout_types.FloatingAttachPoints {
    return switch (placement) {
        .center => .{ .element = .center_center, .parent = .center_center },
        .top => .{ .element = .center_top, .parent = .center_top },
        .bottom, .parent_bottom => .{ .element = .center_bottom, .parent = .center_bottom },
        .top_right => .{ .element = .right_top, .parent = .right_top },
        .bottom_right => .{ .element = .right_bottom, .parent = .right_bottom },
        .below => .{ .element = .left_top, .parent = .left_bottom },
        .below_right => .{ .element = .right_top, .parent = .right_bottom },
        .above => .{ .element = .left_bottom, .parent = .left_top },
    };
}

fn on_frame(placement: Placement) bool {
    return switch (placement) {
        .center, .top, .bottom, .top_right, .bottom_right => true,
        .below, .below_right, .above, .parent_bottom => false,
    };
}

/// Prefer the requested edge. Flip if the other edge fits, else keep the nearest
/// position that shows the whole card. Work in layout units, before rounding.
fn anchor_offset(
    placement: Placement,
    parent: metrics.Rect,
    card: metrics.Size,
    window: metrics.Size,
) layout_types.Vector2 {
    const x = if (placement == .below_right) parent.x + parent.width - card.width else parent.x;
    const above = parent.y - card.height;
    const below = parent.y + parent.height;
    const prefer_up = placement == .above;
    const wanted = if (prefer_up) above else below;
    const other = if (prefer_up) below else above;
    const y = if ((wanted < 0 or wanted + card.height > window.height) and
        other >= 0 and other + card.height <= window.height) other else wanted;
    return .{
        .x = std.math.clamp(x, 0, @max(0, window.width - card.width)) - x,
        .y = std.math.clamp(y, 0, @max(0, window.height - card.height)) - wanted,
    };
}

pub const Anchor = struct {
    id: Id,
    placement: Placement,
    offset: layout_types.Vector2,

    /// A resized or moved opener may change the best offset after Levi solves this frame.
    pub fn settle(anchor: Anchor, ctx: *Context, card: metrics.Rect) void {
        const parent = ctx.box_of(anchor.id) orelse return;
        const size: metrics.Size = .{ .width = card.width, .height = card.height };
        const next = anchor_offset(anchor.placement, parent, size, ctx.metrics.size);
        if (@abs(next.x - anchor.offset.x) > 0.01 or @abs(next.y - anchor.offset.y) > 0.01) {
            ctx.refresh(@src());
        }
    }
};

fn cap_axis(axis: *layout_types.SizingAxis, extent: f32) void {
    switch (axis.type) {
        .percent => {}, // Relative to the opener.
        .fit, .grow, .fixed => {
            const range = &axis.size.min_max;
            range.min = @min(range.min, extent);
            range.max = if (range.max > 0) @min(range.max, extent) else extent;
        },
    }
}

fn open_layer(ctx: *Context, src: SourceLocation, options: Spec) Error!Id {
    if (options.backdrop) assert(on_frame(options.placement));
    const shadow = options.shadow orelse
        (options.card.popup_shadow or options.layer == .menu or options.layer == .modal);
    const trap = options.trap orelse (options.layer == .modal);
    var floating: layout_types.FloatingElementConfig = .{
        .z_index = options.layer.z(),
        .attach_points = if (options.backdrop) .{} else attach_points(options.placement),
        .attach_to = if (on_frame(options.placement)) .root else .parent,
    };
    if (options.origin) |point| {
        assert(!options.backdrop);
        floating.attach_to = .root;
        floating.attach_points = .{ .element = .left_top, .parent = .left_top };
        floating.offset = .{ .x = point.x, .y = point.y };
    }
    if (!options.backdrop) {
        const id = try ctx.make_id(src, options.card.key);
        var declaration = element.box_declaration(ctx, options.card);
        declaration.floating = floating;
        // A caret origin is already in window coordinates, not relative to the opener.
        const anchored = options.origin == null and switch (options.placement) {
            .above, .below, .below_right => ctx.scope.items.len != 0,
            else => false,
        };
        const parent_id: Id = if (anchored) ctx.scope.items[ctx.scope.items.len - 1] else .none;
        if (anchored) {
            const window = ctx.metrics.size;
            cap_axis(&declaration.layout.sizing.width, window.width);
            cap_axis(&declaration.layout.sizing.height, window.height);
            const parent = ctx.box_of(parent_id);
            const prior = ctx.box_of(id);
            if (parent) |anchor| {
                const size: metrics.Size = .{
                    .width = @min(window.width, switch (options.card.width) {
                        .fixed => |w| w,
                        else => if (prior) |r| r.width else 0,
                    }),
                    .height = @min(window.height, switch (options.card.height) {
                        .fixed => |h| h,
                        else => if (prior) |r| r.height else 0,
                    }),
                };
                declaration.floating.offset = anchor_offset(
                    options.placement,
                    anchor,
                    size,
                    window,
                );
            }
            // A fit-sized popup first needs its Levi measure. Settle on its corrected edge.
            if (prior == null or parent == null) ctx.refresh(@src());
        }
        const tag = try ctx.add_tag(id, options.card.tag);
        const label = try ctx.add_text(options.card.accessible_label);
        try ctx.open(id, declaration, card_data(options.card, tag, shadow, label));
        errdefer ctx.close();
        try ctx.layer_push(options.layer, id, 1, trap, options.occlusion);
        if (anchored) ctx.layer_ids.items[ctx.layer_ids.items.len - 1].anchor = .{
            .id = parent_id,
            .placement = options.placement,
            .offset = declaration.floating.offset,
        };
        return id;
    }
    const size = ctx.metrics.size;
    const backdrop_options: element.BoxOptions = .{
        .width = .{ .fixed = size.width },
        .height = .{ .fixed = size.height },
        .fill = .scrim,
        .align_x = switch (options.placement) {
            .top_right, .bottom_right => .end,
            else => .center,
        },
        .align_y = switch (options.placement) {
            .top, .top_right => .start,
            .bottom, .bottom_right => .end,
            else => .center,
        },
    };
    const backdrop = try ctx.make_id(src, .{ .text = "backdrop" });
    var declaration = element.box_declaration(ctx, backdrop_options);
    declaration.floating = floating;
    try ctx.open(backdrop, declaration, .{ .color = .scrim });
    errdefer ctx.close();
    const id = try ctx.make_id(src, options.card.key);
    const tag = try ctx.add_tag(id, options.card.tag);
    const card = element.box_declaration(ctx, options.card);
    const label = try ctx.add_text(options.card.accessible_label);
    try ctx.open(id, card, card_data(options.card, tag, shadow, label));
    errdefer ctx.close();
    try ctx.layer_push(options.layer, backdrop, 2, trap, options.occlusion);
    return id;
}

fn card_data(
    options: element.BoxOptions,
    tag: @import("event.zig").Span,
    shadow: bool,
    label: @import("event.zig").Span,
) @import("command.zig").UserData {
    return .{
        .popup_shadow = shadow,
        .color = options.fill,
        .border_color = options.border_color,
        .border_override = options.border_override,
        .border = options.border,
        .radius = options.radius,
        .tag = tag,
        .semantic = options.semantic,
        .states = options.states,
        .label = label,
    };
}

/// Core frame-level hover tooltip runtime shared by `Context.end()` and `Element.tooltip()`.
pub const tooltip = struct {
    const command = @import("command.zig");
    const elements = @import("elements.zig");
    const event = @import("event.zig");
    const wrap = @import("text_wrap.zig");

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
};
