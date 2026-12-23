//! The Titan runtime and the per-frame core context.
//!
//! `Runtime` lives across frames and owns the keyed state store, the override stack, the recipe
//! metrics and the inspector. `CoreContext` is a value made by `Runtime.begin_frame` for one
//! frame: it borrows the ymui context and the runtime for that frame only, and it is the one
//! bridge from a `ResolvedStyle` to the ymui element calls.

const std = @import("std");
const ymui = @import("ymui");
const tokens = @import("tokens/tokens.zig");
const recipe = @import("recipe.zig");
const state = @import("state.zig");
const scope = @import("scope.zig");
const parts = @import("parts.zig");
const inspector_file = @import("inspector.zig");
const press = @import("base/press.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const element = ymui.element;

pub const Error = parts.Error;
pub const ELEMENT_DEPTH_MAX: u32 = 32;

pub const RuntimeConfig = struct {
    store: state.StoreConfig = .{},
    root: scope.ScopeFrame = .{},
};

pub const Runtime = struct {
    store: state.KeyedStateStore,
    scope: scope.OverrideStack,
    metrics: recipe.RecipeMetrics = .{},
    /// The metrics of the last finished frame.
    last_metrics: recipe.RecipeMetrics = .{},
    inspector: inspector_file.Inspector = .{},
    elements: [ELEMENT_DEPTH_MAX]ymui.Id = undefined,
    element_depth: u32 = 0,
    in_frame: bool = false,

    pub fn init(gpa: Allocator, config: RuntimeConfig) Allocator.Error!Runtime {
        return .{
            .store = try .init(gpa, config.store),
            .scope = .init(config.root),
        };
    }

    pub fn deinit(runtime: *Runtime, gpa: Allocator) void {
        runtime.store.deinit(gpa);
        runtime.* = undefined;
    }

    /// Starts a frame. `io`, when set, times recipe resolution into `metrics.recipe_ns`.
    pub fn begin_frame(runtime: *Runtime, ui: *ymui.Context, io: ?std.Io) CoreContext {
        assert(!runtime.in_frame);
        runtime.in_frame = true;
        runtime.store.begin_frame();
        runtime.scope.reset();
        runtime.inspector.reset();
        runtime.element_depth = 0;
        return .{ .ui = ui, .runtime = runtime, .io = io };
    }

    /// Ends a frame: evicts unseen state and returns the frame's recipe metrics.
    pub fn end_frame(runtime: *Runtime) recipe.RecipeMetrics {
        assert(runtime.in_frame);
        assert(runtime.element_depth == 0);
        assert(runtime.scope.depth == 0);
        runtime.in_frame = false;
        _ = runtime.store.end_frame();
        runtime.last_metrics = runtime.metrics.end_frame();
        return runtime.last_metrics;
    }
};

pub const BoxMeta = struct {
    semantic: ymui.command.Semantic = .none,
    accessible_label: []const u8 = "",
    tag: []const u8 = "",
    state: recipe.InteractionState = .{},
};

pub const CoreContext = struct {
    ui: *ymui.Context,
    runtime: *Runtime,
    io: ?std.Io = null,

    pub fn make_id(
        core: *const CoreContext,
        src: std.lang.SourceLocation,
        key: ymui.id.Key,
    ) Error!ymui.Id {
        return core.ui.make_id(src, key);
    }

    pub fn push_element_scope(core: *CoreContext, id: ymui.Id) Error!void {
        const runtime = core.runtime;
        if (runtime.element_depth >= ELEMENT_DEPTH_MAX) return error.ElementScopeFull;
        runtime.elements[runtime.element_depth] = id;
        runtime.element_depth += 1;
    }

    pub fn pop_element_scope(core: *CoreContext, id: ymui.Id) void {
        const runtime = core.runtime;
        assert(runtime.element_depth > 0);
        assert(runtime.elements[runtime.element_depth - 1] == id);
        runtime.element_depth -= 1;
    }

    pub fn current_element(core: *const CoreContext) ymui.Id {
        const runtime = core.runtime;
        if (runtime.element_depth == 0) return .none;
        return runtime.elements[runtime.element_depth - 1];
    }

    /// What state without an id is kept for: the element scope, in the id scope that is open. Two
    /// instances of one page can be in the same element scope, or in none.
    pub fn state_owner(core: *const CoreContext) ymui.Id {
        const ui = core.ui;
        const around = core.current_element();
        if (ui.id_scope_count == 0) return around;
        const seed = ui.id_scopes[ui.id_scope_count - 1].seed;
        return @fromBackingInt(std.hash.Wyhash.hash(@backingInt(seed), std.mem.asBytes(&around)));
    }

    /// The value of type `T` kept for the current element scope.
    pub fn use_state(core: *CoreContext, comptime T: type, initial: T) Error!*T {
        return core.state_at(T, core.state_owner(), 0, initial);
    }

    /// The value of type `T` kept for element `id` and `tag`.
    pub fn state_at(
        core: *CoreContext,
        comptime T: type,
        id: ymui.Id,
        tag: u32,
        initial: T,
    ) Error!*T {
        return core.runtime.store.get_or_init(
            T,
            .{ .id = id, .type_id = state.type_id(T), .tag = tag },
            initial,
        );
    }

    /// The press status of element `id` from this frame's input.
    pub fn interact(
        core: *CoreContext,
        src: std.lang.SourceLocation,
        id: ymui.Id,
        inert: bool,
    ) Error!press.PressStatus {
        const hit = try element.interact(core.ui, src, id, .{ .disabled = inert });
        return press.update(.{
            .hovered = hit.hovered,
            .pointer_down = hit.pressed,
            .clicked = hit.clicked,
            .key_activated = hit.activated,
            .focused = hit.focused,
            .keyboard_focus = hit.ring,
            .disabled = inert,
        });
    }

    pub fn open_box(
        core: *CoreContext,
        id: ymui.Id,
        style: *const recipe.ResolvedStyle,
        meta: BoxMeta,
    ) Error!void {
        try element.box_open(core.ui, id, box_options(core.ui, style, meta));
    }

    /// A box with no semantic role for one part of a component.
    pub fn open_part(
        core: *CoreContext,
        src: std.lang.SourceLocation,
        key: ymui.id.Key,
        style: *const recipe.ResolvedStyle,
    ) Error!ymui.Id {
        const id = try core.make_id(src, key);
        try element.box_open(core.ui, id, box_options(core.ui, style, .{}));
        return id;
    }

    pub fn close_box(core: *CoreContext) void {
        core.ui.close();
    }

    pub fn text(
        core: *CoreContext,
        src: std.lang.SourceLocation,
        key: ymui.id.Key,
        content: []const u8,
        style: *const recipe.ResolvedStyle,
    ) Error!ymui.Id {
        return element.label(core.ui, src, content, .{
            .key = key,
            .role = text_role(style),
            .ink_override = style.text_color,
            .opacity = @intFromFloat(@round(std.math.clamp(style.opacity, 0, 1) * 255)),
            .wrap = .none,
        });
    }

    pub fn record(core: *CoreContext, entry: inspector_file.ProvenanceRecord) void {
        core.runtime.inspector.record(entry);
    }

    pub fn metrics(core: *CoreContext) *recipe.RecipeMetrics {
        return &core.runtime.metrics;
    }

    pub fn timer_start(core: *const CoreContext) i96 {
        const io = core.io orelse return 0;
        return std.Io.Timestamp.now(io, .awake).nanoseconds;
    }

    pub fn timer_stop(core: *CoreContext, start: i96, caller_patch: bool) void {
        const m = &core.runtime.metrics;
        m.lookups += 1;
        if (caller_patch) m.caller_patches += 1;
        const io = core.io orelse return;
        const elapsed = std.Io.Timestamp.now(io, .awake).nanoseconds - start;
        if (elapsed > 0) m.recipe_ns += @intCast(elapsed);
    }
};

fn alpha(color: tokens.Rgba, opacity: f32) tokens.Rgba {
    var out = color;
    out.a = @intFromFloat(@round(@as(f32, @floatFromInt(color.a)) * std.math.clamp(opacity, 0, 1)));
    return out;
}

/// The ymui space step nearest to `value` (in the unit of the frame).
fn nearest_space(ui: *const ymui.Context, value: f32) ymui.metrics.Space {
    var best: ymui.metrics.Space = .none;
    var best_distance: f32 = std.math.inf(f32);
    for (std.enums.values(ymui.metrics.Space)) |step| {
        const distance = @abs(@as(f32, @floatFromInt(ui.metrics.space(step))) - value);
        if (distance < best_distance) {
            best = step;
            best_distance = distance;
        }
    }
    return best;
}

fn text_role(style: *const recipe.ResolvedStyle) ymui.metrics.TextRole {
    if (style.typography.family == .mono) return .mono;
    return switch (style.type_role) {
        .heading_lg => .h1,
        .heading_md => .h2,
        .heading_sm => .h3,
        .caption => .small,
        .code => .mono,
        .label_strong => .bold,
        .body, .label => switch (style.typography.weight) {
            .regular => .ui,
            .medium => .medium,
            .semibold, .bold => .bold,
        },
    };
}

fn sizing(dimension: @FieldType(recipe.ResolvedStyle, "height")) element.Sizing {
    return switch (dimension) {
        .px => |v| .{ .fixed = v },
        .percent => |v| .{ .percent = v },
        else => .fit,
    };
}

/// Maps a resolved style onto the ymui box options.
pub fn box_options(
    ui: *const ymui.Context,
    style: *const recipe.ResolvedStyle,
    meta: BoxMeta,
) element.BoxOptions {
    var options: element.BoxOptions = .{
        .tag = meta.tag,
        .semantic = meta.semantic,
        .accessible_label = meta.accessible_label,
        .states = .{
            .hover = meta.state.hovered,
            .active = meta.state.active,
            .on = meta.state.checked or meta.state.selected,
            .focus = meta.state.focus_visible,
            .disabled = meta.state.disabled,
            .invalid = meta.state.invalid,
        },
        .direction = switch (style.layout.direction) {
            .row, .row_reverse => .row,
            .column, .column_reverse => .column,
        },
        .padding_x = nearest_space(ui, style.pad_x),
        .padding_y = nearest_space(ui, style.pad_y),
        .gap = nearest_space(ui, style.gap),
        .height = sizing(style.height),
        .width = sizing(style.layout.width),
        .align_y = switch (style.layout.align_items) {
            .center, .baseline => .center,
            .flex_end => .end,
            else => .start,
        },
        .align_x = switch (style.layout.justify_content) {
            .center => .center,
            .flex_end => .end,
            else => .start,
        },
    };
    if (style.fill.a > 0) {
        options.fill = .surface;
        options.fill_override = alpha(style.fill, style.opacity);
    }
    if (style.border_width > 0 and style.border_color.a > 0) {
        options.border = .thin;
        options.border_override = alpha(style.border_color, style.opacity);
    }
    if (style.radius > 0) options.radius = if (style.radius >= 999) .pill else .round;
    if (style.layout.min_width == .px) options.width_min = style.layout.min_width.px;
    return options;
}
