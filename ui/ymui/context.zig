//! The immediate-mode context. A frame is `begin(ctx, input)`, then element calls (each with
//! `@src()` first), then `end(ctx)`, which gives the render commands. Clay computes the
//! boxes; the context keeps what Clay does not: the ids and their scopes, the user data of each
//! command, the frame's text, the focus and the pointer capture, the retained state and the
//! refresh requests.
//!
//! All the memory is taken at `create`: a frame does not allocate. Each list has a limit
//! (`Options`) and a frame that passes one gets an error.

const std = @import("std");
const clay = @import("clay.zig");
const metrics_file = @import("metrics.zig");
const event_file = @import("event.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const state_file = @import("state.zig");
const focus_file = @import("focus.zig");
const zones_file = @import("zones.zig");
const tips = @import("kit/tooltip.zig");
const Layer = @import("layer.zig").Layer;
const view = @import("view.zig");
const Canvas = @import("canvas.zig");
const elements = @import("elements.zig");
const levi_frame_mod = @import("levi_frame.zig");
const LeviFrame = levi_frame_mod.LeviFrame;

const assert = std.debug.assert;
const log = std.log.scoped(.ymui);
const refresh_log = std.log.scoped(.ymui_refresh);

const Metrics = metrics_file.Metrics;
const Rect = metrics_file.Rect;
const Point = metrics_file.Point;
const Size = metrics_file.Size;
const TextRole = metrics_file.TextRole;
const Event = event_file.Event;
const EventList = event_file.EventList;
const Span = event_file.Span;
const Command = command.Command;
const UserData = command.UserData;
const DataIndex = command.DataIndex;
const Frame = command.Frame;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const legacy_ids = @import("legacy_ids.zig");

/// Clay's default element / hashmap / render-command capacity.
pub const CLAY_ELEMENTS_DEFAULT: u32 = 8192;
/// Bounded maximum Clay element capacity when recovering from capacity errors (~40 MiB arena).
pub const CLAY_ELEMENTS_MAX: u32 = 65536;
/// The elements of one frame of a desktop window. A code line draws up to 64 parts, so the
/// default budget ends at about 60 visible lines of dense code. A tall window shows more than
/// 100 lines in each of two panes (the timeline and a diff or a file): 2 * 108 * 64 parts.
pub const WINDOW_ELEMENTS_MAX: u32 = 16384;
/// Clay's default persistent text-measurement word cache capacity.
pub const CLAY_MEASURE_WORDS_DEFAULT: u32 = 16384;
/// Bounded maximum Clay text-measurement word cache capacity (~2.6 MiB words buffer).
pub const CLAY_MEASURE_WORDS_MAX: u32 = 131072;
/// Longest Clay error text kept for layout error reporting.
pub const CLAY_ERROR_TEXT_MAX: usize = 512;
/// Active layout backend. `.levi` is the native Zig layout engine (default); `.clay` remains
/// available temporarily for differential tests until Clay is removed in WP5b.
pub const LayoutBackend = enum { levi, clay };

pub const Options = struct {
    /// Active layout solver backend (default: native Zig Levi).
    backend: LayoutBackend = .levi,
    /// Elements and texts of one frame (bounded by `clay_elements_max`).
    elements_max: u32 = 4096,
    commands_max: u32 = 8192,
    /// Clay's element, hashmap, and command limit; grows up to `CLAY_ELEMENTS_MAX`.
    clay_elements_max: u32 = CLAY_ELEMENTS_DEFAULT,
    /// Clay's persistent measured-word cache capacity; grows up to `CLAY_MEASURE_WORDS_MAX`.
    clay_measure_words_max: u32 = CLAY_MEASURE_WORDS_DEFAULT,
    events_max: u32 = 4096,
    /// The frame's text: the events' text and the texts of the elements.
    text_bytes_max: u32 = 1 << 20,
    /// The nesting of elements.
    depth_max: u32 = 64,
    state_slots_max: u32 = 1024,
    state_keep_frames: u32 = 0,
    /// The deferred layers (toasts, menus, modals) of one frame.
    layers_max: u32 = 64,
    theme: command.Theme = .default,
    /// Every animation ends in the frame that starts it (G6). The app can change
    /// `Context.reduce_motion` at any time.
    reduce_motion: bool = false,
    /// Log the source of each refresh (scope `.ymui_refresh`): the answer to "why did this
    /// frame draw". The app sets it from its settings or environment.
    log_refresh: bool = false,
    /// Log drag transitions at their caller, under the ymui_drag scope.
    log_drag: bool = false,
    view_compare: bool = false,
    /// Use ink alignment for single-line fields and validation icons.
    form_ink_alignment: bool = false,
    log_match: bool = false,
    /// Supply a clock to time explicit build zones by call site.
    zone_io: ?std.Io = null,
    /// A build that runs out of elements ends early: `renderer.run_frame` closes the open
    /// elements, draws what fits, logs the overflow once and returns the frame, not the error.
    draw_on_overflow: bool = false,

    /// The budget of a desktop window: a frame of visible lines only, each line dense. Clay
    /// starts at the same count and grows on demand (`Context.recover_layout_error`).
    pub const window: Options = .{
        .elements_max = WINDOW_ELEMENTS_MAX,
        .commands_max = 2 * WINDOW_ELEMENTS_MAX,
        .clay_elements_max = WINDOW_ELEMENTS_MAX,
    };
};

comptime {
    assert(WINDOW_ELEMENTS_MAX <= CLAY_ELEMENTS_MAX);
}

/// Cap band in logical pixels relative to the top of the supplied line slot.
pub const InkBand = struct { top: f32, bottom: f32 };

/// The longest whole-codepoint prefix from a byte offset that fits within a width budget.
pub const FitResult = struct {
    len: usize,
    width: f32,
};

/// The renderer's text measure in the frame's unit. It is the Clay measure callback, so the
/// context holds it from `begin` to `end` only.
pub const MeasureText = struct {
    function: *const fn (renderer: *anyopaque, role: TextRole, text: []const u8) Size,
    cap_function: ?*const fn (*anyopaque, metrics_file.LabelType, Rect) ?InkBand = null,
    label_function: ?*const fn (*anyopaque, metrics_file.LabelType, []const u8) Size = null,
    fit_from_function: ?*const fn (
        *anyopaque,
        metrics_file.LabelType,
        []const u8,
        usize,
        f32,
    ) FitResult = null,
    para_advances_function: ?*const fn (
        *anyopaque,
        metrics_file.LabelType,
        []const u8,
    ) ?[]const f32 = null,
    now_ns_function: ?*const fn (*anyopaque) u64 = null,
    renderer: *anyopaque,
    /// Changes when the measure of a text changes (a new density, ui scale or font): a cache
    /// of measured text keys on it with the width.
    generation: u32 = 0,

    pub fn label(measure: MeasureText, kind: metrics_file.LabelType, bytes: []const u8) Size {
        if (measure.label_function) |call| return call(measure.renderer, kind, bytes);
        return measure.function(measure.renderer, kind.role, bytes);
    }

    pub fn fit_from(
        measure: MeasureText,
        kind: metrics_file.LabelType,
        bytes: []const u8,
        from_byte: usize,
        max_width: f32,
    ) ?FitResult {
        const call = measure.fit_from_function orelse return null;
        return call(measure.renderer, kind, bytes, from_byte, max_width);
    }
    pub fn para_advances(
        measure: MeasureText,
        kind: metrics_file.LabelType,
        bytes: []const u8,
    ) ?[]const f32 {
        const call = measure.para_advances_function orelse return null;
        return call(measure.renderer, kind, bytes);
    }

    pub fn now_ns(measure: MeasureText) ?u64 {
        const call = measure.now_ns_function orelse return null;
        return call(measure.renderer);
    }

    /// The measure of a renderer type with `fn measure_text(*R, TextRole, []const u8) Size`,
    /// and `fn measure_generation(*const R) u32` if its measure can change (else 0).
    pub fn of(renderer: anytype) MeasureText {
        const R = @TypeOf(renderer.*);
        const Adapter = struct {
            fn cap(raw: *anyopaque, kind: metrics_file.LabelType, slot: Rect) ?InkBand {
                const typed: *R = @ptrCast(@alignCast(raw));
                return typed.cap_ink(kind, slot);
            }
            fn label(
                opaque_renderer: *anyopaque,
                kind: metrics_file.LabelType,
                bytes: []const u8,
            ) Size {
                const typed: *R = @ptrCast(@alignCast(opaque_renderer));
                return typed.measure_label(kind, bytes);
            }
            fn fit_from_call(
                opaque_renderer: *anyopaque,
                kind: metrics_file.LabelType,
                bytes: []const u8,
                from_byte: usize,
                max_width: f32,
            ) FitResult {
                const typed: *R = @ptrCast(@alignCast(opaque_renderer));
                return typed.fit_from(kind, bytes, from_byte, max_width);
            }
            fn para_advances_call(
                opaque_renderer: *anyopaque,
                kind: metrics_file.LabelType,
                bytes: []const u8,
            ) ?[]const f32 {
                const typed: *R = @ptrCast(@alignCast(opaque_renderer));
                return typed.para_advances(kind, bytes);
            }
            fn now_ns_call(opaque_renderer: *anyopaque) u64 {
                const typed: *R = @ptrCast(@alignCast(opaque_renderer));
                return typed.now_ns();
            }
            fn measure(opaque_renderer: *anyopaque, role: TextRole, text: []const u8) Size {
                const typed: *R = @ptrCast(@alignCast(opaque_renderer));
                return typed.measure_text(role, text);
            }
        };
        const has_generation = @hasDecl(R, "measure_generation");
        const generation = if (has_generation) renderer.measure_generation() else 0;
        return .{
            .function = Adapter.measure,
            .cap_function = if (@hasDecl(R, "cap_ink")) Adapter.cap else null,
            .label_function = if (@hasDecl(R, "measure_label")) Adapter.label else null,
            .fit_from_function = if (@hasDecl(R, "fit_from")) Adapter.fit_from_call else null,
            .para_advances_function = if (@hasDecl(R, "para_advances"))
                Adapter.para_advances_call
            else
                null,
            .now_ns_function = if (@hasDecl(R, "now_ns")) Adapter.now_ns_call else null,
            .renderer = renderer,
            .generation = generation,
        };
    }
};

/// Reading is optional. A platform probes only for an open menu, and reads only on Paste.
pub const Clipboard = union(enum) {
    unavailable,
    memory: []const u8,
    platform: struct {
        has_text: *const fn () bool,
        read: *const fn ([]u8) ?[]const u8,
    },

    pub fn available(source: Clipboard) bool {
        return switch (source) {
            .unavailable => false,
            .memory => |bytes| bytes.len > 0,
            .platform => |provider| provider.has_text(),
        };
    }

    pub fn read(source: Clipboard, scratch: []u8) ?[]const u8 {
        return switch (source) {
            .unavailable => null,
            .memory => |bytes| if (bytes.len <= scratch.len) bytes else null,
            .platform => |provider| provider.read(scratch),
        };
    }
};

/// What a renderer's `clipboard_set` returns when the copy does not reach the clipboard.
pub const CopyError = error{ ClipboardTooLarge, OutOfMemory, ClipboardRefused };

/// Why a copy did not reach the clipboard.
pub const CopyFailure = enum(u8) {
    /// Over the renderer's clipboard limit.
    too_large,
    /// No memory for the copy.
    out_of_memory,
    /// The system clipboard refused the text.
    refused,

    pub fn of(err: CopyError) CopyFailure {
        return switch (err) {
            error.ClipboardTooLarge => .too_large,
            error.OutOfMemory => .out_of_memory,
            error.ClipboardRefused => .refused,
        };
    }
};

pub const Input = struct {
    metrics: Metrics,
    events: *const EventList,
    measure: MeasureText,
    support_hover: bool = false,
    /// The renderer's clock, for `wake_at`.
    now_ms: u64 = 0,
    /// The width at the left of the top strip that the window's own buttons take (macOS).
    title_inset: f32 = 0,
    /// Latest pointer coordinates when motion events were filtered out before the frame.
    pointer_position: ?Point = null,
};
pub const Error = error{
    EventListFull,
    TextFull,
    ElementsFull,
    CommandsFull,
    TooDeep,
    LayersFull,
    ViewsFull,
} || state_file.Error;

/// Why an event does not go to an element (G2). `yes` is a match.
pub const Match = enum(u8) {
    yes,
    /// Another element took it before.
    handled,
    /// A key or a paste, and the element has not the focus.
    not_focused,
    /// A pointer event, and another element holds the capture.
    captured,
    /// The pointer is outside the element's box.
    outside,
    /// The pointer is inside the box but outside the visible part (the clip).
    clipped,
    /// The pointer is over a layer above the element's layer (a popup, a modal).
    occluded,
};

/// An element as `match` sees it: its id, its box and its clip, from the last layout.
pub const Target = struct {
    id: Id,
    box: Rect,
    /// The visible part of the box after clipping, or null if there is no clip.
    clip: ?Rect = null,
    layer: Layer = .page,
};

/// A place where a frame read the pointer. A pointer move after the frame needs a new frame
/// only when it changes the answer of one of them (`Context.motion_matters`).
pub const Probe = union(enum) {
    /// `match_point` of the target: a move over its edge, its clip or an occluder.
    target: Target,
    /// Whether the box holds the pointer.
    box: Rect,
    /// The place of the pointer in the box: each move into, out of or inside it.
    track: Rect,
};

/// Which pointer moves the last frame reads.
pub const MotionScope = enum {
    /// The moves that change the answer of a probe of the frame.
    probes,
    /// Each move: the frame read the pointer outside a probe, or its probes did not fit.
    all,
};

/// A box of a layer from the last layout: nothing under it in a lower layer takes the pointer.
pub const Occlusion = enum { block, except_scroll };

pub const Occluder = struct {
    mode: Occlusion = .block,
    box: Rect,
    layer: Layer,
};

/// The focus event that comes before a left press (G3): an element can take the focus and
/// leave the press to another one.
const PointerFocus = struct {
    position: Point,
    handled: bool = false,
};

const TagId = enum(u64) {
    _,

    fn from_text(tag: []const u8) TagId {
        return @fromBackingInt(std.hash.Wyhash.hash(0, tag));
    }
};

const Tagged = struct {
    key: TagId,
    id: Id,
    tag: Span,
};

/// The declaration tree, including elements with no paint commands.
pub const Declaration = struct {
    source: SourceLocation,
    parent: Id,
    layout_id: u32,
    layer: Layer,
    text_data: DataIndex = .none,
    // Layout ancestry can differ from id ancestry (for example, for tabs and popups).
    clip_parent: Id = .none,
    clip_x: bool = false,
    clip_y: bool = false,
};

const PendingSurface = struct { rectangle: u32, clip: u32 };

const LayerEntry = struct {
    anchor: ?@import("layer.zig").Anchor = null,
    mode: Occlusion,
    id: Id,
    layer: Layer,
};

const OpenLayer = struct {
    previous: Layer,
    /// The elements that `Overlay.end` closes: the card, and the backdrop when there is one.
    closes: u8,
    trap: bool,
};

/// Layers open inside layers (a menu in a modal) at most this deep.
pub const layer_depth_max = 4;
/// The bytes of an IME composition that the context keeps; a longer one shows its start.
pub const composition_bytes_max = 512;

pub const Context = struct {
    options: Options,
    views: view.Store,
    clipboard: Clipboard = .unavailable,
    clay_memory: []align(64) u8 = &.{},
    clay_context: ?*clay.Context = null,
    levi_frame: ?LeviFrame = null,
    clay_elements_max: u32,
    clay_measure_words_max: u32,
    clay_error: ?clay.ErrorType = null,
    clay_error_count: u32 = 0,
    clay_error_text_buf: [CLAY_ERROR_TEXT_MAX]u8 = undefined,
    clay_error_text_len: u16 = 0,
    clay_error_logged: std.EnumSet(clay.ErrorType) = .empty,

    metrics: Metrics = .cells(0, 0),
    measure: ?MeasureText = null,
    /// The generation of the measures in Clay's text cache.
    measure_generation: u32 = 0,
    now_ms: u64 = 0,
    /// The width at the left of the top strip that the window's own buttons take (`Input`).
    title_inset: f32 = 0,
    /// The elements whose boxes drag the window; `end` puts their boxes in `Extras.drag`.
    drag_ids: [command.WindowDrag.rects_max]Id = undefined,
    drag_id_count: u8 = 0,
    in_frame: bool = false,
    frame_index: u64 = 0,

    events: std.ArrayList(Event),
    /// Fixed capacity: Clay holds pointers into it until `end`.
    text: std.ArrayList(u8),
    data: std.ArrayList(UserData),
    commands: std.ArrayList(Command),
    canvas: Canvas.FrameStorage,
    /// Indexed by the element's DataIndex. Only live during surface pairing.
    surfaces: []PendingSurface,
    surface_clips: []u32,
    ids: std.AutoHashMapUnmanaged(Id, Declaration),
    previous_ids: std.AutoHashMapUnmanaged(Id, Declaration),
    /// Ids that came twice in the frame: a call in a loop without a key (G1).
    duplicate_ids: u32 = 0,
    /// The first duplicate outside the legacy list. The testing renderer rejects the frame.
    duplicate_source: ?SourceLocation = null,
    /// The first SettingsRow opened inside another SettingsRow. Rejected by the testing renderer.
    nested_settings_row_source: ?SourceLocation = null,
    /// The first Toggle with an empty label outside a titled SettingsRow.
    unnamed_toggle_source: ?SourceLocation = null,
    /// Open SettingsRow depth in this frame, child-indented bitmask, and active row titles.
    settings_row_depth: u8 = 0,
    settings_row_child_mask: u16 = 0,
    settings_row_titles: [SETTINGS_ROWS_MAX]Span = @splat(.empty),
    /// The first element of this frame that did not fit `Options.elements_max`.
    overflow_source: ?SourceLocation = null,
    /// The overflow is logged once per context, not once per frame.
    overflow_logged: bool = false,
    build_zones: zones_file.Table = .{},
    scope: std.ArrayList(Id),

    focus: Id = .none,
    capture: Id = .none,
    drag: @import("drag.zig").State = .{},
    /// Read it with `pointer_match`, `pointer_in`, `pointer_tracked` or `pointer_any`: each
    /// read is a probe, and a pointer move that changes no probe's answer draws no frame.
    pointer_position: Point = .{ .x = -1, .y = -1 },
    /// The pointer reads of this frame (`Probe`); `options.elements_max` of them.
    probes: std.ArrayList(Probe),
    /// Clipped interactive hover bounds exported at `end` for OS mouse-motion filtering.
    hover_rects_buf: std.ArrayList(Rect),
    /// Continuous-tracking bounds exported at `end` (sliders, charts, hover cursors).
    track_rects_buf: std.ArrayList(Rect),
    /// True when the next frame requires every mouse motion (drag, capture, open menu, overflow).
    motion_all_flag: bool = true,
    motion_scope: MotionScope = .probes,
    pointer_down: bool = false,
    redo: bool = false,
    /// The modifier keys of the last key or pointer event: those held now.
    mods: event_file.Modifiers = .none,
    window_focused: bool = true,
    support_hover: bool = false,
    tooltip_request: ?tips.Request = null,
    tooltip_state: tips.State = .{},
    store: state_file.Store,
    tabs: focus_file.Tabs,
    pointer_focus: std.ArrayList(PointerFocus),
    /// The test tags of this frame (G9).
    tags: std.ArrayList(Tagged),
    /// The layer of the elements that open now.
    layer: Layer = .page,
    layer_stack: std.ArrayList(OpenLayer),
    /// The layers of this frame; their boxes become the occluders at `end`.
    layer_ids: std.ArrayList(LayerEntry),
    /// From the last layout.
    occluders: std.ArrayList(Occluder),
    /// Scroll containers of this frame; resolved to `scroll_claims` at `end`.
    scroll_entries: [SCROLL_CLAIMS_MAX]ScrollEntry = undefined,
    scroll_entry_count: u8 = 0,
    scroll_claims: [SCROLL_CLAIMS_MAX]ScrollClaim = undefined,
    scroll_claim_count: u8 = 0,
    /// True while a menu layer (Select, Menu, popover) was open on the previous or current frame.
    menu_open_prev: bool = false,
    menu_open_now: bool = false,
    reduce_motion: bool,
    shadows: bool = true,
    extras: command.Extras = .{},
    /// The copy of the build before this one did not reach the clipboard: read in this build.
    copy_failed: ?CopyFailure = null,
    /// A failed copy of this build, set after it ends (`renderer.run_frame`): the next build
    /// reads it as `copy_failed`.
    copy_failed_next: ?CopyFailure = null,
    scroll_viewport: ?ScrollViewport = null,
    scroll_viewports: [command.ScrollHints.MAX_REGIONS]ScrollViewport = undefined,
    scroll_viewport_count: u8 = 0,
    caret_owner: Id = .none,
    refresh_source: ?SourceLocation = null,
    wake_at_ms: ?u64 = null,
    /// The IME composition after the frame's events (`Compose`); the focused text input shows
    /// it at its caret. A commit (a key with text), a focus change and an empty compose end it.
    composition_bytes: [composition_bytes_max]u8 = undefined,
    composition_len: u16 = 0,
    composition_cursor: u16 = 0,
    /// A composition ran before the frame's events: the input's keys until the commit are the
    /// IME's.
    composing_at_begin: bool = false,
    focus_at_begin: Id = .none,
    /// The element store of `elements.mount`.
    window: elements.Window,

    pub const SETTINGS_ROWS_MAX: u8 = 16;
    pub const SCROLL_CLAIMS_MAX: usize = 64;

    pub const ScrollEntry = struct {
        id: Id,
        wheel_id: Id,
        depth: u16 = 0,
        layer: Layer = .page,
        can_up: bool = false,
        can_down: bool = false,
        can_left: bool = false,
        can_right: bool = false,
    };

    pub const ScrollClaim = struct {
        id: Id,
        depth: u16,
        layer: Layer,
        box: Rect,
        clip: ?Rect,
        can_up: bool,
        can_down: bool,
        can_left: bool,
        can_right: bool,
    };

    pub fn create(gpa: std.mem.Allocator, options: Options) error{OutOfMemory}!*Context {
        assert(options.clay_elements_max > 0 and options.clay_elements_max <= CLAY_ELEMENTS_MAX);
        assert(options.elements_max <= options.clay_elements_max);
        assert(options.clay_measure_words_max >= 32 and
            options.clay_measure_words_max <= CLAY_MEASURE_WORDS_MAX);
        assert(options.clay_measure_words_max / 32 <= options.clay_elements_max);
        assert(options.depth_max > 0);
        const ctx = try gpa.create(Context);
        errdefer gpa.destroy(ctx);
        var clay_memory: []align(64) u8 = &.{};
        var levi_frame: ?LeviFrame = null;
        if (options.backend == .clay) {
            // A clip record for each element of the last frame and of this one.
            const clips_max: i32 = @intCast(2 * options.elements_max);
            const clay_bytes = clay.ymui_clay_min_memory_size(
                @intCast(options.clay_elements_max),
                @intCast(options.clay_measure_words_max),
            ) + clay.ymui_clay_clips_bytes(clips_max);
            clay_memory = try gpa.alignedAlloc(u8, .@"64", clay_bytes);
        } else {
            levi_frame = try LeviFrame.init(gpa, options.clay_elements_max, options.depth_max);
        }
        errdefer {
            if (clay_memory.len > 0) gpa.free(clay_memory);
            if (levi_frame) |*lf| lf.deinit(gpa);
        }
        var events: std.ArrayList(Event) = try .initCapacity(gpa, options.events_max);
        errdefer events.deinit(gpa);
        var text: std.ArrayList(u8) = try .initCapacity(gpa, options.text_bytes_max);
        errdefer text.deinit(gpa);
        var data: std.ArrayList(UserData) = try .initCapacity(gpa, options.elements_max);
        errdefer data.deinit(gpa);
        var commands: std.ArrayList(Command) = try .initCapacity(gpa, options.commands_max);
        errdefer commands.deinit(gpa);
        const surfaces = try gpa.alloc(PendingSurface, options.elements_max);
        errdefer gpa.free(surfaces);
        const surface_clips = try gpa.alloc(u32, options.depth_max);
        errdefer gpa.free(surface_clips);
        var ids: std.AutoHashMapUnmanaged(Id, Declaration) = .empty;
        try ids.ensureTotalCapacity(gpa, options.elements_max);
        errdefer ids.deinit(gpa);
        var previous_ids: std.AutoHashMapUnmanaged(Id, Declaration) = .empty;
        try previous_ids.ensureTotalCapacity(gpa, options.elements_max);
        errdefer previous_ids.deinit(gpa);
        var scope: std.ArrayList(Id) = try .initCapacity(gpa, options.depth_max);
        errdefer scope.deinit(gpa);
        var store: state_file.Store = try .init(gpa, options.state_slots_max, options.state_keep_frames);
        errdefer store.deinit(gpa);
        var tabs: focus_file.Tabs = try .init(gpa, options.elements_max);
        errdefer tabs.deinit(gpa);
        var pointer_focus: std.ArrayList(PointerFocus) = try .initCapacity(gpa, options.events_max);
        errdefer pointer_focus.deinit(gpa);
        var tags: std.ArrayList(Tagged) = try .initCapacity(gpa, options.elements_max);
        errdefer tags.deinit(gpa);
        var layer_stack: std.ArrayList(OpenLayer) = try .initCapacity(gpa, layer_depth_max);
        errdefer layer_stack.deinit(gpa);
        var layer_ids: std.ArrayList(LayerEntry) = try .initCapacity(gpa, options.layers_max);
        errdefer layer_ids.deinit(gpa);
        var occluders: std.ArrayList(Occluder) = try .initCapacity(gpa, options.layers_max);
        errdefer occluders.deinit(gpa);
        var probes: std.ArrayList(Probe) = try .initCapacity(gpa, options.elements_max);
        errdefer probes.deinit(gpa);
        const hover_cap = options.elements_max + options.layers_max + 1;
        var hover_rects_buf: std.ArrayList(Rect) = try .initCapacity(gpa, hover_cap);
        errdefer hover_rects_buf.deinit(gpa);
        var track_rects_buf: std.ArrayList(Rect) = try .initCapacity(gpa, options.elements_max);
        errdefer track_rects_buf.deinit(gpa);

        var views = try view.Store.init(gpa);
        errdefer views.deinit(gpa);
        var window: elements.Window = try .init(gpa, options.elements_max, elements.TEXT_BYTES_MAX);
        errdefer window.deinit(gpa);

        // Clay can call the error handler from `Clay_Initialize`.
        ctx.clay_error = null;
        ctx.clay_error_count = 0;
        ctx.clay_error_text_len = 0;
        var clay_context: ?*clay.Context = null;
        if (options.backend == .clay) {
            const clips_max: i32 = @intCast(2 * options.elements_max);
            const arena = clay.Clay_CreateArenaWithCapacityAndMemory(
                clay_memory.len,
                clay_memory.ptr,
            );
            const previous = clay.Clay_GetCurrentContext();
            clay_context = clay.ymui_clay_initialize(
                arena,
                .{},
                .{
                    .error_handler_function = on_clay_error,
                    .user_data = ctx,
                },
                @intCast(options.clay_elements_max),
                @intCast(options.clay_measure_words_max),
            ) orelse return error.OutOfMemory;
            if (!clay.ymui_clay_clips_capacity(clips_max)) {
                if (previous != null) clay.Clay_SetCurrentContext(previous);
                return error.OutOfMemory;
            }
            // Clay makes the new context current; the caller's current one stays.
            if (previous != null) clay.Clay_SetCurrentContext(previous);
        }
        ctx.* = .{
            .options = options,
            .views = views,
            .clay_memory = clay_memory,
            .clay_context = clay_context,
            .levi_frame = levi_frame,
            .clay_elements_max = options.clay_elements_max,
            .clay_measure_words_max = options.clay_measure_words_max,
            .events = events,
            .text = text,
            .data = data,
            .commands = commands,
            .canvas = .{ .gpa = gpa },
            .surfaces = surfaces,
            .surface_clips = surface_clips,
            .ids = ids,
            .previous_ids = previous_ids,
            .scope = scope,
            .store = store,
            .tabs = tabs,
            .pointer_focus = pointer_focus,
            .tags = tags,
            .layer_stack = layer_stack,
            .layer_ids = layer_ids,
            .occluders = occluders,
            .probes = probes,
            .hover_rects_buf = hover_rects_buf,
            .track_rects_buf = track_rects_buf,
            .reduce_motion = options.reduce_motion,
            .window = window,
        };
        return ctx;
    }

    pub fn destroy(ctx: *Context, gpa: std.mem.Allocator) void {
        assert(!ctx.in_frame);
        if (ctx.clay_context) |cc| {
            if (clay.Clay_GetCurrentContext() == cc) clay.Clay_SetCurrentContext(null);
        }
        if (ctx.levi_frame) |*lf| lf.deinit(gpa);
        ctx.window.deinit(gpa);
        ctx.views.deinit(gpa);
        ctx.track_rects_buf.deinit(gpa);
        ctx.hover_rects_buf.deinit(gpa);
        ctx.probes.deinit(gpa);
        ctx.occluders.deinit(gpa);
        ctx.layer_ids.deinit(gpa);
        ctx.layer_stack.deinit(gpa);
        ctx.tags.deinit(gpa);
        ctx.pointer_focus.deinit(gpa);
        ctx.tabs.deinit(gpa);
        ctx.store.deinit(gpa);
        ctx.scope.deinit(gpa);
        ctx.previous_ids.deinit(gpa);
        ctx.ids.deinit(gpa);
        gpa.free(ctx.surface_clips);
        gpa.free(ctx.surfaces);
        ctx.commands.deinit(gpa);
        ctx.canvas.deinit();
        ctx.data.deinit(gpa);
        ctx.text.deinit(gpa);
        ctx.events.deinit(gpa);
        if (ctx.clay_memory.len > 0) gpa.free(ctx.clay_memory);
        gpa.destroy(ctx);
    }

    /// The id of an element at `src` in the current scope. A second equal id in one frame is
    /// counted and logged, and gets a new id, so Clay sees no duplicate.
    pub fn make_id(ctx: *Context, src: SourceLocation, key: Key) Error!Id {
        assert(ctx.in_frame);
        const parent: Id = if (ctx.scope.items.len > 0) ctx.scope.items[ctx.scope.items.len - 1] else .none;
        return ctx.add_id(parent, src, id_file.make(parent, src, key));
    }

    /// The id of an element from a 64-bit name in the current scope: one hash of 8 bytes, not
    /// of the source location. The element API names its elements so; `src` goes in the logs.
    pub fn make_id_of(ctx: *Context, src: SourceLocation, name: u64) Error!Id {
        assert(ctx.in_frame);
        const depth = ctx.scope.items.len;
        const parent: Id = if (depth > 0) ctx.scope.items[depth - 1] else .none;
        const value = std.hash.Wyhash.hash(@backingInt(parent), std.mem.asBytes(&name));
        return ctx.add_id(parent, src, @fromBackingInt(if (value == 0) 1 else value));
    }

    fn note_duplicate(ctx: *Context, src: SourceLocation) void {
        if (ctx.duplicate_source != null) return;
        if (legacy_ids.cell_text.matches(src)) return;
        if (legacy_ids.positional.matches(src)) {
            // Generated ids all have one source. Check the nearest hand-written parent,
            // not the generated source alone: two new trees at the root must still fail.
            var depth = ctx.scope.items.len;
            while (depth > 0) {
                depth -= 1;
                const parent = ctx.ids.get(ctx.scope.items[depth]) orelse continue;
                if (std.mem.eql(u8, parent.source.file, "elements.zig")) continue;
                for (legacy_ids.POSITIONAL_PARENTS) |site| {
                    if (site.matches(parent.source)) return;
                }
                break;
            }
        }
        ctx.duplicate_source = src;
    }

    /// Keeps the first element of the frame that did not fit, for the overflow log.
    pub fn note_overflow(ctx: *Context, src: SourceLocation) void {
        if (ctx.overflow_source == null) ctx.overflow_source = src;
    }

    /// Records `made` as an id of this frame; a second equal id gets a new one.
    fn add_id(ctx: *Context, parent: Id, src: SourceLocation, made: Id) Error!Id {
        var id = made;
        if (ctx.ids.count() >= ctx.options.elements_max) {
            ctx.note_overflow(src);
            return error.ElementsFull;
        }
        if (ctx.ids.contains(id)) {
            ctx.duplicate_ids += 1;
            ctx.note_duplicate(src);
            log.debug("{s}:{d}:{d}: the same id twice in one frame; pass a key", .{ src.file, src.line, src.column });
            var attempt: u64 = 0;
            while (ctx.ids.contains(id)) : (attempt += 1) {
                assert(attempt < ctx.options.elements_max);
                id = id_file.make(id, src, .{ .number = attempt });
            }
        }
        ctx.ids.putAssumeCapacityNoClobber(id, .{
            .source = src,
            .parent = parent,
            .layout_id = if (ctx.options.backend == .levi) levi_frame_mod.NONE else id.clay_id().id,
            .layer = ctx.layer,
        });
        return id;
    }

    fn add_data(ctx: *Context, data: UserData) Error!DataIndex {
        if (ctx.data.items.len >= ctx.options.elements_max) {
            if (ctx.ids.get(data.id)) |decl| ctx.note_overflow(decl.source);
            return error.ElementsFull;
        }
        const index: u32 = @intCast(ctx.data.items.len);
        ctx.data.appendAssumeCapacity(data);
        return @fromBackingInt(index);
    }

    /// Opens an element: Clay gets the declaration, and the element becomes the id scope of
    /// the elements in it until `close`.
    pub fn open(ctx: *Context, id: Id, declaration: clay.ElementDeclaration, data: UserData) Error!void {
        assert(ctx.in_frame);
        assert(id != .none);
        if (ctx.scope.items.len >= ctx.options.depth_max) return error.TooDeep;
        var with_data = data;
        with_data.id = id;
        const index = try ctx.add_data(with_data);
        var element = declaration;
        element.user_data = encode(index);
        // Clay emits the custom face before its children. Carry the index, not a data pointer.
        if (data.composer_hill != null) element.custom.custom_data = element.user_data;
        if (data.image != null) element.image.image_data = element.user_data;
        switch (ctx.options.backend) {
            .levi => ctx.levi_frame.?.open(ctx, id, element, index),
            .clay => {
                const clay_id = id.clay_id();
                clay.Clay__OpenElementWithId(.{ .id = clay_id.id, .base_id = clay_id.id });
                clay.Clay__ConfigureOpenElementPtr(&element);
            },
        }
        if (ctx.ids.getPtr(id)) |decl| {
            decl.clip_parent = switch (declaration.floating.attach_to) {
                .none => ctx.scope.getLastOrNull() orelse .none,
                .parent => if (declaration.floating.clip_to == .attached_parent)
                    ctx.scope.getLastOrNull() orelse .none
                else
                    .none,
                .root, .element_with_id => .none,
            };
            decl.clip_x = declaration.clip.horizontal;
            decl.clip_y = declaration.clip.vertical;
        }
        ctx.scope.appendAssumeCapacity(id);
    }

    pub fn close(ctx: *Context) void {
        assert(ctx.in_frame);
        assert(ctx.scope.items.len > 0);
        const id = ctx.scope.pop().?;
        switch (ctx.options.backend) {
            .levi => ctx.levi_frame.?.close(ctx),
            .clay => clay.Clay__CloseElement(),
        }
        view.closed(ctx, id);
    }

    /// A text in the open element. The bytes are copied into the frame's text.
    pub fn text_element(
        ctx: *Context,
        id: Id,
        bytes: []const u8,
        config: clay.TextElementConfig,
        data: UserData,
    ) Error!void {
        assert(ctx.in_frame);
        const span = try ctx.add_text(bytes);
        var with_data = data;
        with_data.id = id;
        with_data.contents = span;
        if (with_data.label.len == 0) with_data.label = span;
        const index = try ctx.add_data(with_data);
        var text_config = config;
        text_config.user_data = encode(index);
        // Keep differently sized labels apart in Clay's measurement cache.
        text_config.font_id = (@as(u16, @backingInt(data.icon_size)) << 13) |
            (@as(u16, @backingInt(data.type_style)) << 11) |
            (@as(u16, @backingInt(data.icon)) << 4) | @backingInt(data.role);
        if (data.text_width == .advance) text_config.font_id |= 1 << 15;
        const decl = ctx.ids.getPtr(id).?;
        decl.text_data = index;
        decl.clip_parent = ctx.scope.getLastOrNull() orelse .none;
        switch (ctx.options.backend) {
            .levi => ctx.levi_frame.?.text_element(ctx, id, span, text_config, index),
            .clay => {
                decl.layout_id = clay.ymui_open_text(.{
                    .length = @intCast(span.len),
                    .chars = ctx.text.items.ptr + span.start,
                }, text_config);
            },
        }
    }

    pub fn open_view_marker(
        ctx: *Context,
        marker_id: Id,
        slot_index: u8,
        saved_outer: clay.Dimensions,
    ) void {
        assert(ctx.in_frame);
        assert(ctx.options.backend == .levi);
        ctx.levi_frame.?.open_view_marker(ctx, marker_id, slot_index, saved_outer);
    }

    pub fn unrounded_size_of(ctx: *const Context, id: Id) ?Size {
        if (ctx.options.backend != .levi) return null;
        const decl = ctx.ids.getPtr(id) orelse return null;
        return ctx.levi_frame.?.unrounded_size_of(decl.layout_id);
    }

    pub fn layout_element_count(ctx: *const Context) u32 {
        return switch (ctx.options.backend) {
            .levi => ctx.levi_frame.?.element_count(),
            .clay => @intCast(@max(clay.ymui_clay_layout_element_count(), 0)),
        };
    }

    pub fn record_layout_error(ctx: *Context, kind: clay.ErrorType, detail: []const u8) void {
        if (ctx.clay_error == null) {
            ctx.clay_error = kind;
            const len = @min(detail.len, ctx.clay_error_text_buf.len);
            @memcpy(ctx.clay_error_text_buf[0..len], detail[0..len]);
            ctx.clay_error_text_len = @intCast(len);
        }
        ctx.clay_error_count += 1;
        log.debug("layout: {t}: {s}", .{ kind, detail });
    }

    /// Match the icon ink to the first line of the label without changing their layout boxes.
    pub fn align_icon_to_label(ctx: *Context, icon: Id, label: Id) void {
        ctx.align_icon_ink(icon, label, .bands);
    }

    /// Match the icon ink center to the ink center of a capital on the label's first line.
    pub fn align_icon_to_capital(ctx: *Context, icon: Id, label: Id) void {
        ctx.align_icon_ink(icon, label, .capital);
    }

    /// Match the icon ink center to the vertical middle of the box `box`.
    pub fn center_icon_ink(ctx: *Context, icon: Id, box: Id) void {
        if (ctx.metrics.unit == .cell) return;
        assert(ctx.in_frame);
        const icon_index = ctx.ids.get(icon).?.text_data;
        assert(icon_index != .none);
        const data = &ctx.data.items[@backingInt(icon_index)];
        assert(data.icon != .none);
        data.ink_anchor = .{ .box = box };
    }

    fn align_icon_ink(ctx: *Context, icon: Id, label: Id, center: command.InkCenter) void {
        if (ctx.metrics.unit == .cell) return;
        assert(ctx.in_frame);
        const icon_index = ctx.ids.get(icon).?.text_data;
        const label_index = ctx.ids.get(label).?.text_data;
        assert(icon_index != .none);
        assert(label_index != .none);
        const text = ctx.data.items[@backingInt(label_index)];
        const data = &ctx.data.items[@backingInt(icon_index)];
        assert(data.icon != .none);
        const kind: metrics_file.LabelType = .{ .role = text.role, .style = text.type_style };
        const line = ctx.label_size(kind, " ").height;
        data.ink_anchor = .{ .adjacent_text = .{
            .id = label,
            .line_height = line,
            .kind = kind,
            .center = center,
        } };
    }

    /// Copies bytes into the frame's text, which renderers read through spans.
    pub fn add_text(ctx: *Context, bytes: []const u8) Error!Span {
        const start: u32 = @intCast(ctx.text.items.len);
        ctx.text.appendSliceBounded(bytes) catch return error.TextFull;
        return .{ .start = start, .len = @intCast(bytes.len) };
    }

    pub fn rgba_of(ctx: *const Context, token: command.ColorToken) clay.Color {
        const color = ctx.options.theme.rgba(token);
        return .{
            .r = @floatFromInt(color.r),
            .g = @floatFromInt(color.g),
            .b = @floatFromInt(color.b),
            .a = @floatFromInt(color.a),
        };
    }

    /// Exact pen distance, without reserving a whole device pixel at a span boundary.
    pub fn text_advance(ctx: *const Context, role: TextRole, bytes: []const u8) f32 {
        assert(ctx.in_frame);
        const measure = ctx.measure.?;
        return measure.function(measure.renderer, role, bytes).width;
    }

    /// The size of a text with the renderer's measure; in a frame only.
    pub fn text_size(ctx: *const Context, role: TextRole, bytes: []const u8) Size {
        assert(ctx.in_frame);
        const measure = ctx.measure.?;
        var size = measure.function(measure.renderer, role, bytes);
        size.width = ctx.metrics.text_width(size.width);
        return size;
    }

    /// A line box includes leading. Use its cap band to align gaps between visible text;
    /// a size-only renderer has no band and the caller can use the slot as a fallback.
    pub fn cap_ink(ctx: *const Context, role: TextRole, slot: Rect) ?InkBand {
        return ctx.label_cap_ink(.{ .role = role }, slot);
    }

    /// `cap_ink` of a label type: a type style with its own em has its own capital band.
    pub fn label_cap_ink(ctx: *const Context, kind: metrics_file.LabelType, slot: Rect) ?InkBand {
        assert(ctx.in_frame);
        const m = ctx.measure.?;
        const cap = m.cap_function orelse return null;
        return cap(m.renderer, kind, slot);
    }

    /// The same type and advances as the corresponding label command.
    pub fn label_size(ctx: *const Context, kind: metrics_file.LabelType, bytes: []const u8) Size {
        assert(ctx.in_frame);
        return ctx.measure.?.label(kind, bytes);
    }

    /// Puts `bytes` on the clipboard at the end of the frame (`Extras.clipboard`).
    pub fn copy(ctx: *Context, bytes: []const u8) Error!void {
        ctx.extras.clipboard = try ctx.add_text(bytes);
    }

    /// The window title of this frame (`Extras.title`): a renderer shows it when it changes.
    pub fn set_title(ctx: *Context, bytes: []const u8) Error!void {
        ctx.extras.title = try ctx.add_text(bytes);
    }

    /// An element whose box drags the window: `end` puts the box of this frame's layout in
    /// `Extras.drag`.
    pub fn window_drag(ctx: *Context, id: Id) void {
        assert(ctx.in_frame);
        assert(ctx.drag_id_count < ctx.drag_ids.len);
        ctx.drag_ids[ctx.drag_id_count] = id;
        ctx.drag_id_count += 1;
    }

    /// The caret of the focused input, with its box relative to the box of `owner`: the end of
    /// the frame places it in this frame's layout, so a box that moved takes its caret along.
    pub fn set_caret(ctx: *Context, owner: Id, caret: command.Caret) void {
        assert(ctx.in_frame);
        assert(owner != .none);
        ctx.caret_owner = owner;
        ctx.extras.caret = caret;
    }

    /// True when a `.menu` layer opened in the previous or current frame.
    pub fn menu_open(ctx: *const Context) bool {
        return ctx.menu_open_prev or ctx.menu_open_now;
    }

    /// The box of an element in the last layout, or null when it was not in it.
    pub fn box_of(ctx: *const Context, id: Id) ?Rect {
        if (ctx.options.backend == .clay) assert(clay.Clay_GetCurrentContext() == ctx.clay_context);
        return ctx.views.boxes.get(id) orelse ctx.clay_box(id);
    }

    pub fn clay_box(ctx: *const Context, id: Id) ?Rect {
        return switch (ctx.options.backend) {
            .levi => ctx.levi_frame.?.box_of(id),
            .clay => blk: {
                const layout_id = if (ctx.ids.getPtr(id)) |decl|
                    decl.layout_id
                else
                    id.clay_id().id;
                break :blk layout_box(layout_id);
            },
        };
    }

    fn layout_box(layout_id: u32) ?Rect {
        const data = clay.Clay_GetElementData(.{ .id = layout_id });
        if (!data.found) return null;
        const box = data.bounding_box;
        return .{ .x = box.x, .y = box.y, .width = box.width, .height = box.height };
    }

    /// The events of this frame: elements read them and mark what they take.
    pub fn frame_events(ctx: *Context) []Event {
        return ctx.events.items;
    }

    /// The IME composition now, and its cursor in bytes.
    pub fn composition(ctx: *const Context) struct { []const u8, u32 } {
        return .{ ctx.composition_bytes[0..ctx.composition_len], ctx.composition_cursor };
    }

    /// Keeps the start of `bytes` that fits, cut at a codepoint edge.
    fn set_composition(ctx: *Context, bytes: []const u8, cursor: u32) void {
        var len: usize = @min(bytes.len, composition_bytes_max);
        // A codepoint has at most 3 continuation bytes to step back over.
        for (0..3) |_| {
            if (len == 0 or len == bytes.len) break;
            if (bytes[len] & 0xc0 != 0x80) break;
            len -= 1;
        }
        @memcpy(ctx.composition_bytes[0..len], bytes[0..len]);
        ctx.composition_len = @intCast(len);
        ctx.composition_cursor = @intCast(@min(cursor, len));
    }

    /// Text of an event (a key's text, a paste).
    pub fn event_text(ctx: *const Context, span: Span) []const u8 {
        assert(span.start + span.len <= ctx.text.items.len);
        return ctx.text.items[span.start..][0..span.len];
    }

    /// The title of the innermost open `SettingsRow`, or empty outside a titled row.
    pub fn settings_row_title(ctx: *const Context) []const u8 {
        if (ctx.settings_row_depth == 0) return "";
        const slot = ctx.settings_row_depth - 1;
        if (slot >= SETTINGS_ROWS_MAX) return "";
        return ctx.event_text(ctx.settings_row_titles[slot]);
    }

    /// Whether `event` goes to `target` (G2). The holder of the capture gets every pointer
    /// event but the wheel, also outside its box.
    pub fn match(
        ctx: *const Context,
        event: *const Event,
        target: Target,
        src: SourceLocation,
    ) Match {
        const reason = ctx.match_event(event, target);
        if (ctx.options.log_match and reason != .yes) {
            log.info("{s}:{d}:{d}: {t} refused by {x}: {t}", .{
                src.file, src.line, src.column, event.data, @backingInt(target.id), reason,
            });
        }
        return reason;
    }

    fn match_event(ctx: *const Context, event: *const Event, target: Target) Match {
        if (event.handled) return .handled;
        const position: Point = switch (event.data) {
            .key, .paste, .compose => return if (ctx.focus == target.id) .yes else .not_focused,
            .resize, .focus_gained, .focus_lost, .wake => return .yes,
            .mouse => |mouse| mouse.position,
            .motion => |motion| motion.position,
            .wheel => |wheel| wheel.position,
            .pinch => |pinch| pinch.position,
            .drop => |drop| drop.position,
        };
        if (event.data == .wheel or event.data == .pinch) {
            return ctx.point_route(position, target, true);
        }
        if (ctx.capture != .none) return if (ctx.capture == target.id) .yes else .captured;
        return ctx.match_point(position, target);
    }

    /// Whether a point is on the visible part of `target`, with no layer above it there.
    pub fn match_point(ctx: *const Context, position: Point, target: Target) Match {
        return ctx.point_route(position, target, false);
    }

    fn point_route(ctx: *const Context, position: Point, target: Target, wheel: bool) Match {
        if (!target.box.contains(position)) return .outside;
        if (target.clip) |clip| {
            if (!clip.contains(position)) return .clipped;
        }
        for (ctx.occluders.items) |occluder| {
            if (@backingInt(occluder.layer) <= @backingInt(target.layer)) continue;
            if (wheel and occluder.mode == .except_scroll) continue;
            if (occluder.box.contains(position)) return .occluded;
        }
        return .yes;
    }

    /// Record an open scroll container so outer containers defer wheel events while it
    /// can still scroll in the wheel direction, and chain once it reaches a boundary.
    pub fn record_scroll(ctx: *Context, entry: ScrollEntry) void {
        assert(ctx.in_frame);
        if (ctx.scroll_entry_count >= SCROLL_CLAIMS_MAX) return;
        var stored = entry;
        stored.depth = @intCast(@min(ctx.scope.items.len, std.math.maxInt(u16)));
        stored.layer = ctx.layer;
        ctx.scroll_entries[ctx.scroll_entry_count] = stored;
        ctx.scroll_entry_count += 1;
    }

    pub const ScrollViewport = struct { id: Id, offset_y: f32 };

    /// Registers a scrollable viewport and its drawn vertical offset so the frame exports a
    /// bounded `ScrollHints` list (up to `command.ScrollHints.MAX_REGIONS` regions per frame).
    pub fn add_scroll_viewport(ctx: *Context, id: Id, offset_y: f32) void {
        assert(ctx.in_frame);
        const entry: ScrollViewport = .{ .id = id, .offset_y = offset_y };
        ctx.scroll_viewport = entry;
        for (ctx.scroll_viewports[0..ctx.scroll_viewport_count]) |*existing| {
            if (existing.id == id) {
                existing.offset_y = offset_y;
                return;
            }
        }
        if (ctx.scroll_viewport_count < command.ScrollHints.MAX_REGIONS) {
            ctx.scroll_viewports[ctx.scroll_viewport_count] = entry;
            ctx.scroll_viewport_count += 1;
        }
    }

    /// True when a deeper scroll container from the last frame contains `event`'s pointer
    /// and can still scroll in the requested wheel direction.
    pub fn wheel_claimed_by_child(
        ctx: *const Context,
        event: *const Event,
        outer_id: Id,
        down: f32,
        right: f32,
    ) bool {
        const wheel = switch (event.data) {
            .wheel => |w| w,
            else => return false,
        };
        const outer_depth: u16 = @intCast(@min(ctx.scope.items.len + 1, std.math.maxInt(u16)));
        for (ctx.scroll_claims[0..ctx.scroll_claim_count]) |claim| {
            if (claim.id == outer_id) continue;
            if (claim.layer != ctx.layer) continue;
            if (claim.depth <= outer_depth) continue;
            if (!claim.box.contains(wheel.position)) continue;
            if (claim.clip) |clip| {
                if (!clip.contains(wheel.position)) continue;
            }
            const vertical = (down < 0 and claim.can_up) or (down > 0 and claim.can_down);
            const horizontal = (right < 0 and claim.can_left) or (right > 0 and claim.can_right);
            if (vertical or horizontal) return true;
        }
        return false;
    }

    /// The pointer is over `target`, and no other element holds the capture.
    pub fn hovered(ctx: *Context, target: Target) bool {
        if (ctx.capture != .none and ctx.capture != target.id) return false;
        return ctx.pointer_match(target) == .yes;
    }

    /// `match_point` at the pointer, kept as a probe.
    pub fn pointer_match(ctx: *Context, target: Target) Match {
        ctx.probe(.{ .target = target });
        return ctx.match_point(ctx.pointer_position, target);
    }

    /// Whether `box` holds the pointer, kept as a probe.
    pub fn pointer_in(ctx: *Context, box: Rect) bool {
        ctx.probe(.{ .box = box });
        return box.contains(ctx.pointer_position);
    }

    /// The pointer, for a frame that draws by its place in `box`: each move in the box draws.
    pub fn pointer_tracked(ctx: *Context, box: Rect) Point {
        ctx.probe(.{ .track = box });
        return ctx.pointer_position;
    }

    /// The pointer, for a frame that reads each of its moves: a popup that follows it, or a
    /// drag that holds the capture.
    pub fn pointer_any(ctx: *Context) Point {
        ctx.motion_scope = .all;
        return ctx.pointer_position;
    }

    fn probe(ctx: *Context, item: Probe) void {
        if (ctx.probes.items.len == ctx.probes.capacity) {
            ctx.motion_scope = .all;
            return;
        }
        ctx.probes.appendAssumeCapacity(item);
    }

    /// Hoverable element bounds from the last completed frame.
    pub fn hover_rects(ctx: *const Context) []const Rect {
        assert(!ctx.in_frame);
        return ctx.hover_rects_buf.items;
    }

    /// True when the last completed frame requires continuous pointer tracking.
    pub fn motion_all(ctx: *const Context) bool {
        assert(!ctx.in_frame);
        return ctx.motion_all_flag;
    }

    /// Motion filter snapshot exported from the last completed frame.
    pub fn motion_filter(ctx: *const Context) command.MotionFilter {
        assert(!ctx.in_frame);
        return .{
            .hover_rects = ctx.hover_rects_buf.items,
            .track_rects = ctx.track_rects_buf.items,
            .motion_all = ctx.motion_all_flag,
            .mods = ctx.mods,
            .pointer = ctx.pointer_position,
        };
    }

    /// Whether the last frame changes with `motion`: a drag, a held capture, other modifier
    /// keys, or a move that changes the answer of one of its probes.
    pub fn motion_matters(ctx: *const Context, motion: event_file.Motion) bool {
        assert(!ctx.in_frame);
        if (motion.button != null) return true;
        if (ctx.capture != .none or ctx.pointer_down or ctx.drag.owner != .none) return true;
        if (ctx.menu_open_now) return true;
        if (!motion.mods.eql(ctx.mods)) return true;
        switch (ctx.motion_scope) {
            .all => return true,
            .probes => {},
        }
        const from = ctx.pointer_position;
        const to = motion.position;
        for (ctx.probes.items) |item| switch (item) {
            .target => |target| {
                const was = ctx.match_point(from, target) == .yes;
                if (was != (ctx.match_point(to, target) == .yes)) return true;
            },
            .box => |box| if (box.contains(from) != box.contains(to)) return true,
            .track => |box| if (box.contains(from) or box.contains(to)) return true,
        };
        return false;
    }
    /// Moves the pointer with no frame, for a motion that `motion_matters` refused.
    pub fn pointer_move(ctx: *Context, motion: event_file.Motion) void {
        assert(!ctx.in_frame);
        assert(!ctx.motion_matters(motion));
        ctx.pointer_position = motion.position;
    }

    /// Takes the focus events (G3) on `target`: the element gets the focus; the press after
    /// each one stays in the list for any element.
    pub fn take_focus(ctx: *Context, target: Target) bool {
        var taken = false;
        for (ctx.pointer_focus.items) |*item| {
            if (item.handled) continue;
            if (ctx.capture != .none and ctx.capture != target.id) continue;
            if (ctx.match_point(item.position, target) != .yes) continue;
            item.handled = true;
            ctx.focus = target.id;
            taken = true;
        }
        return taken;
    }

    /// Moves the focus from the keyboard: the ring shows (G3 and the tab order).
    pub fn focus_from_keyboard(ctx: *Context, id: Id, src: SourceLocation) void {
        ctx.focus = id;
        ctx.tabs.visible = true;
        ctx.refresh(src);
    }

    /// Until `capture_release` or the left release, `id` gets every pointer event but the
    /// wheel, also outside its box (G4). An element that is not drawn loses it.
    pub fn capture_set(ctx: *Context, id: Id) void {
        assert(id != .none);
        ctx.capture = id;
    }

    pub fn capture_release(ctx: *Context, id: Id) void {
        if (ctx.capture == id) ctx.capture = .none;
    }

    /// The target of an element in the current layer, with its box and clip from the last layout.
    pub fn target_of(ctx: *const Context, id: Id) ?Target {
        if (ctx.options.backend == .clay) assert(clay.Clay_GetCurrentContext() == ctx.clay_context);
        const ids = if (ctx.in_frame) &ctx.previous_ids else &ctx.ids;
        const decl = ids.getPtr(id) orelse {
            const box = ctx.box_of(id) orelse return null;
            return .{ .id = id, .box = box, .layer = ctx.layer };
        };
        const box = ctx.views.boxes.get(id) orelse switch (ctx.options.backend) {
            .levi => ctx.levi_frame.?.box_of(id),
            .clay => layout_box(decl.layout_id),
        } orelse return null;
        var target: Target = .{ .id = id, .box = box, .layer = ctx.layer };
        var parent = decl.clip_parent;
        for (0..ctx.options.depth_max) |_| {
            if (parent == .none) break;
            const ancestor = ids.getPtr(parent) orelse break;
            if (ancestor.clip_x or ancestor.clip_y) {
                const clip = ctx.views.boxes.get(parent) orelse switch (ctx.options.backend) {
                    .levi => ctx.levi_frame.?.box_of(parent),
                    .clay => layout_box(ancestor.layout_id),
                } orelse {
                    target.clip = .{};
                    return target;
                };
                var visible = target.clip orelse box;
                if (ancestor.clip_x) {
                    const right = @min(visible.x + visible.width, clip.x + clip.width);
                    visible.x = @max(visible.x, clip.x);
                    visible.width = @max(0, right - visible.x);
                }
                if (ancestor.clip_y) {
                    const bottom = @min(visible.y + visible.height, clip.y + clip.height);
                    visible.y = @max(visible.y, clip.y);
                    visible.height = @max(0, bottom - visible.y);
                }
                target.clip = visible;
            }
            parent = ancestor.clip_parent;
        }
        assert(parent == .none or !ids.contains(parent));
        return target;
    }

    /// Adds `id` as a tab stop and answers its focus. A stop takes an unused Enter or Space
    /// while it holds the focus: `activated`.
    pub fn tab_stop(ctx: *Context, id: Id, kind: focus_file.TabKind, index: u16) Error!TabHit {
        try ctx.tabs.add(id, index);
        var hit: TabHit = .{ .focused = ctx.focus == id };
        hit.ring = hit.focused and ctx.tabs.visible;
        if (!hit.focused) return hit;
        if (kind == .field) return hit;
        for (ctx.events.items) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (!key.mods.is_none()) continue;
            const activates = switch (key.code) {
                .enter => true,
                .codepoint => key.codepoint == ' ',
                else => false,
            };
            if (!activates) continue;
            event.handled = true;
            hit.activated = true;
        }
        return hit;
    }

    pub fn tab_group_begin(ctx: *Context, index: u16, trap: bool) void {
        ctx.tabs.group_begin(index, trap);
    }

    pub fn tab_group_end(ctx: *Context) void {
        ctx.tabs.group_end();
    }

    /// Records the test tag of `id` (G9) and gives its span for the user data.
    pub fn add_tag(ctx: *Context, id: Id, tag: []const u8) Error!Span {
        if (tag.len == 0) return .empty;
        if (ctx.tags.items.len >= ctx.tags.capacity) return error.ElementsFull;
        const span = try ctx.add_text(tag);
        ctx.record_tag(id, span);
        return span;
    }

    pub fn record_tag(ctx: *Context, id: Id, span: Span) void {
        ctx.tags.appendAssumeCapacity(.{
            .id = id,
            .key = .from_text(ctx.event_text(span)),
            .tag = span,
        });
    }

    /// The element with `tag` in the last frame.
    pub fn find_tag(ctx: *const Context, tag: []const u8) ?Id {
        if (tag.len > ctx.options.text_bytes_max) return null;
        const key: TagId = .from_text(tag);
        for (ctx.tags.items) |item| {
            if (item.key == key) return item.id;
        }
        return null;
    }

    /// The tag of `id` in the last frame.
    pub fn tag_of(ctx: *const Context, id: Id) ?[]const u8 {
        for (ctx.tags.items) |item| {
            if (item.id == id) return ctx.event_text(item.tag);
        }
        return null;
    }

    /// Opens a layer: the elements until `layer_pop` draw after the page, in the order of the
    /// layers' priority, and a trap keeps Tab in it.
    pub fn layer_push(
        ctx: *Context,
        layer: Layer,
        id: Id,
        closes: u8,
        trap: bool,
        mode: Occlusion,
    ) Error!void {
        assert(closes > 0);
        ctx.views.mark_live();
        if (ctx.layer_stack.items.len >= layer_depth_max) return error.TooDeep;
        if (ctx.layer_ids.items.len >= ctx.layer_ids.capacity) return error.LayersFull;
        ctx.layer_ids.appendAssumeCapacity(.{ .id = id, .layer = layer, .mode = mode });
        ctx.layer_stack.appendAssumeCapacity(.{ .previous = ctx.layer, .closes = closes, .trap = trap });
        ctx.layer = layer;
        // The card (and optional backdrop) opened before the push.
        for (ctx.scope.items[ctx.scope.items.len - closes ..]) |root| {
            ctx.ids.getPtr(root).?.layer = layer;
        }
        if (trap) ctx.tabs.group_begin(0, true);
    }

    pub fn layer_pop(ctx: *Context) void {
        const open_layer = ctx.layer_stack.pop().?;
        if (open_layer.trap) ctx.tabs.group_end();
        for (0..open_layer.closes) |_| ctx.close();
        ctx.layer = open_layer.previous;
    }

    /// Marks `event` as taken by the element at `src`.
    pub fn handle(ctx: *const Context, event: *Event, src: SourceLocation) void {
        _ = ctx;
        assert(!event.handled);
        event.handled = true;
        log.debug("{s}:{d}: handled {t}", .{ src.file, src.line, event.data });
    }

    /// Takes every pointer press of this frame and its focus event, for a layer that opens in
    /// this frame: it has no box in the last layout, so no occluder keeps the presses from the
    /// elements under it, and no element there takes the focus.
    pub fn drop_presses(ctx: *Context, src: SourceLocation) void {
        assert(ctx.in_frame);
        for (ctx.events.items) |*event| {
            if (event.handled) continue;
            const mouse = switch (event.data) {
                .mouse => |mouse| mouse,
                else => continue,
            };
            if (mouse.action == .press) ctx.handle(event, src);
        }
        for (ctx.pointer_focus.items) |*item| item.handled = true;
    }

    /// Asks for one more frame after this one (G5).
    pub fn refresh(ctx: *Context, src: SourceLocation) void {
        ctx.views.mark_live();
        if (ctx.options.log_refresh) refresh_log.info("frame {d} refresh from {s}:{d}:{d}", .{
            ctx.frame_index,
            src.file,
            src.line,
            src.column,
        });
        if (ctx.refresh_source == null) ctx.refresh_source = src;
    }

    /// This frame is wrong: build it again at once, before it is painted. A second redo in a
    /// row is a refresh: the next frame fixes it. reference: src/gui/app_center.odin:343-348
    pub fn redo_frame(ctx: *Context, src: SourceLocation) void {
        ctx.redo = true;
        ctx.refresh(src);
    }

    /// The renderer's monotonic clock in nanoseconds when available; null in deterministic test
    /// renderers that supply no sub-millisecond clock.
    pub fn now_ns(ctx: *const Context) ?u64 {
        const measure = ctx.measure orelse return null;
        return measure.now_ns();
    }

    /// Asks for a frame at `time_ms` on the renderer's clock (G5).
    pub fn wake_at(ctx: *Context, time_ms: u64, src: SourceLocation) void {
        ctx.views.wake_at(time_ms, src);
        if (ctx.options.log_refresh) {
            refresh_log.info("wake at {d} ms from {s}:{d}", .{ time_ms, src.file, src.line });
        }
        if (ctx.wake_at_ms) |current| {
            if (time_ms >= current) return;
        }
        ctx.wake_at_ms = time_ms;
    }

    /// Use `defer ctx.zone_end(start)` in the same frame and clock scope.
    pub fn zone_begin(ctx: *const Context, comptime src: SourceLocation) ?zones_file.Start {
        return zones_file.begin(ctx.options.zone_io, src);
    }

    pub fn zone_end(ctx: *Context, start: ?zones_file.Start) void {
        ctx.build_zones.end(ctx.options.zone_io, start);
    }

    /// The retained value of `T` for an element (G8).
    pub fn state(ctx: *Context, comptime T: type, id: Id, slot: u32, initial: T) Error!*T {
        ctx.views.mark_live();
        return ctx.store.get(T, .{ .id = id, .slot = slot }, initial);
    }

    /// Reads an existing retained value of `T` without allocating a slot.
    pub fn peek_state(ctx: *const Context, comptime T: type, id: Id, slot: u32) ?*const T {
        return ctx.store.peek(T, .{ .id = id, .slot = slot });
    }

    /// Dismisses any pending, visible, or closing tooltip so a richer hover overlay
    /// replaces it cleanly without drawing two hovers at once.
    pub fn clear_tooltip(ctx: *Context) void {
        ctx.tooltip_request = null;
        tips.clear_state(&ctx.tooltip_state);
    }

    /// Text of the first Clay error recorded during the last frame.
    pub fn clay_error_text(ctx: *const Context) []const u8 {
        return ctx.clay_error_text_buf[0..ctx.clay_error_text_len];
    }

    /// Reports a Clay layout error once per error kind to `err_out`, and grows Clay capacity
    /// (bounded by `CLAY_ELEMENTS_MAX` and `CLAY_MEASURE_WORDS_MAX`) when the error is a
    /// capacity error. Returns true when capacity grew so the caller can retry on the next frame.
    pub fn recover_layout_error(
        ctx: *Context,
        gpa: std.mem.Allocator,
        err_out: *std.Io.Writer,
    ) bool {
        assert(!ctx.in_frame);
        const kind = ctx.clay_error orelse return false;
        if (!ctx.clay_error_logged.contains(kind)) {
            ctx.clay_error_logged.insert(kind);
            write_layout_error(err_out, kind, ctx.clay_error_text()) catch |err| {
                log.warn("layout error write failed: {t}", .{err});
            };
        }
        if (!is_capacity_error(kind)) return false;

        var new_elements = ctx.clay_elements_max;
        var new_words = ctx.clay_measure_words_max;
        switch (kind) {
            .text_measurement_capacity_exceeded => {
                if (ctx.clay_measure_words_max >= CLAY_MEASURE_WORDS_MAX) return false;
                new_words = @min(ctx.clay_measure_words_max * 2, CLAY_MEASURE_WORDS_MAX);
                new_elements = @max(new_elements, new_words / 32);
            },
            .arena_capacity_exceeded,
            .elements_capacity_exceeded,
            .hash_map_capacity_exceeded,
            => {
                if (ctx.clay_elements_max >= CLAY_ELEMENTS_MAX) return false;
                new_elements = @min(ctx.clay_elements_max * 2, CLAY_ELEMENTS_MAX);
                new_words = @min(
                    @max(ctx.clay_measure_words_max, new_elements * 2),
                    CLAY_MEASURE_WORDS_MAX,
                );
            },
            else => unreachable,
        }
        return switch (ctx.options.backend) {
            .levi => ctx.grow_levi(gpa, new_elements),
            .clay => ctx.grow_clay(gpa, new_elements, new_words),
        };
    }

    fn grow_levi(ctx: *Context, gpa: std.mem.Allocator, new_elements: u32) bool {
        const new_commands_max = @max(ctx.options.commands_max, new_elements);
        if (new_commands_max > ctx.options.commands_max) {
            ctx.commands.ensureTotalCapacity(gpa, new_commands_max) catch return false;
        }
        const grown = LeviFrame.init(gpa, new_elements, ctx.options.depth_max) catch return false;
        if (ctx.levi_frame) |*old| old.deinit(gpa);
        ctx.levi_frame = grown;
        ctx.clay_elements_max = new_elements;
        ctx.options.commands_max = new_commands_max;
        ctx.motion_scope = .all;
        return true;
    }

    fn grow_clay(
        ctx: *Context,
        gpa: std.mem.Allocator,
        new_elements: u32,
        new_words: u32,
    ) bool {
        const new_commands_max = @max(ctx.options.commands_max, new_elements);
        if (new_commands_max > ctx.options.commands_max) {
            ctx.commands.ensureTotalCapacity(gpa, new_commands_max) catch return false;
        }
        const clips_max: i32 = @intCast(@max(2 * ctx.options.elements_max, new_elements));
        const clay_bytes = clay.ymui_clay_min_memory_size(
            @intCast(new_elements),
            @intCast(new_words),
        ) + clay.ymui_clay_clips_bytes(clips_max);
        const new_memory = gpa.alignedAlloc(u8, .@"64", clay_bytes) catch return false;

        const previous = clay.Clay_GetCurrentContext();
        const was_current = previous == ctx.clay_context;
        const arena = clay.Clay_CreateArenaWithCapacityAndMemory(new_memory.len, new_memory.ptr);
        const new_clay_context = clay.ymui_clay_initialize(
            arena,
            .{},
            .{
                .error_handler_function = on_clay_error,
                .user_data = ctx,
            },
            @intCast(new_elements),
            @intCast(new_words),
        ) orelse {
            if (previous != null) clay.Clay_SetCurrentContext(previous);
            gpa.free(new_memory);
            return false;
        };
        if (!clay.ymui_clay_clips_capacity(clips_max)) {
            if (previous != null) clay.Clay_SetCurrentContext(previous);
            gpa.free(new_memory);
            return false;
        }
        if (!was_current) clay.Clay_SetCurrentContext(previous);

        gpa.free(ctx.clay_memory);
        ctx.clay_memory = new_memory;
        ctx.clay_context = new_clay_context;
        ctx.clay_elements_max = new_elements;
        ctx.clay_measure_words_max = new_words;
        ctx.options.commands_max = new_commands_max;
        ctx.motion_scope = .all;
        return true;
    }

    fn span_of(ctx: *const Context, slice: clay.StringSlice) Span {
        if (slice.length == 0) return .empty;
        const base = @intFromPtr(ctx.text.items.ptr);
        const start = @intFromPtr(slice.chars.?) - base;
        const len: usize = @intCast(slice.length);
        assert(start + len <= ctx.text.items.len);
        return .{ .start = @intCast(start), .len = @intCast(len) };
    }
};

fn write_layout_error(
    err_out: *std.Io.Writer,
    kind: clay.ErrorType,
    detail: []const u8,
) std.Io.Writer.Error!void {
    try err_out.print("ymir: layout error: {t}: {s}\n", .{ kind, detail });
    try err_out.flush();
}

/// True when a Clay error comes from an internal arena, element, hashmap, or text cache limit.
pub fn is_capacity_error(kind: clay.ErrorType) bool {
    return switch (kind) {
        .arena_capacity_exceeded,
        .elements_capacity_exceeded,
        .text_measurement_capacity_exceeded,
        .hash_map_capacity_exceeded,
        => true,
        .text_measurement_function_not_provided,
        .duplicate_id,
        .floating_container_parent_not_found,
        .percentage_over_1,
        .internal_error,
        .unbalanced_open_close,
        => false,
    };
}

fn encode(index: DataIndex) ?*anyopaque {
    return @ptrFromInt(@as(usize, @backingInt(index)) + 1);
}

fn decode(pointer: ?*anyopaque) DataIndex {
    const value = @intFromPtr(pointer);
    if (value == 0) return .none;
    return @fromBackingInt(@as(u32, @intCast(value - 1)));
}

fn on_clay_error(error_data: clay.ErrorData) callconv(.c) void {
    const ctx: *Context = @ptrCast(@alignCast(error_data.user_data.?));
    const text = error_data.error_text;
    const bytes = if (text.chars) |chars| chars[0..@intCast(text.length)] else "";
    if (ctx.clay_error == null) {
        ctx.clay_error = error_data.error_type;
        const len = @min(bytes.len, ctx.clay_error_text_buf.len);
        @memcpy(ctx.clay_error_text_buf[0..len], bytes[0..len]);
        ctx.clay_error_text_len = @intCast(len);
    }
    ctx.clay_error_count += 1;
    log.debug("clay: {t}: {s}", .{ error_data.error_type, bytes });
}

fn measure_text(
    slice: clay.StringSlice,
    config: *clay.TextElementConfig,
    user_data: ?*anyopaque,
) callconv(.c) clay.Dimensions {
    const ctx: *Context = @ptrCast(@alignCast(user_data.?));
    const index = decode(config.user_data);
    const data: UserData = if (index == .none) .{} else ctx.data.items[@backingInt(index)];
    if (data.icon != .none and ctx.metrics.unit == .pixel) {
        const side = data.icon_size.pixels(data.icon) * ctx.metrics.line / 20;
        return .{ .width = side, .height = side };
    }
    const bytes = if (slice.chars) |chars| chars[0..@intCast(slice.length)] else "";
    const measure = ctx.measure.?;
    const kind: metrics_file.LabelType = .{ .role = data.role, .style = data.type_style };
    var size = measure.label(kind, bytes);
    // Clay asks for one word at a time. Round once per complete label, not once per
    // fragment: rounding the fragments would move the last word of a long line.
    if (ctx.metrics.density > 0 and index != .none and bytes.len > 0) {
        if (data.text_width == .advance) return .{ .width = size.width, .height = size.height };
        const all = ctx.event_text(data.contents);
        if (bytes.ptr + bytes.len == all.ptr + all.len) {
            const raw = if (bytes.len == all.len)
                size.width
            else
                measure.label(kind, all).width;
            size.width += ctx.metrics.text_width(raw) - raw;
        }
    }
    return .{ .width = size.width, .height = size.height };
}

/// What `tab_stop` answers for this frame.
pub const TabHit = struct {
    focused: bool = false,
    /// Focused, and the focus came from the keyboard: draw the focus look.
    ring: bool = false,
    /// Focused, and Enter or Space came: act as on a click.
    activated: bool = false,
};

/// Starts a frame: copies the events and their text, and opens Clay's layout.
pub fn begin(ctx: *Context, input: Input) Error!void {
    assert(!ctx.in_frame);
    ctx.events.clearRetainingCapacity();
    ctx.text.clearRetainingCapacity();
    ctx.data.clearRetainingCapacity();
    ctx.commands.clearRetainingCapacity();
    ctx.canvas.reset();
    ctx.scope.clearRetainingCapacity();
    ctx.duplicate_ids = 0;
    ctx.duplicate_source = null;
    ctx.nested_settings_row_source = null;
    ctx.unnamed_toggle_source = null;
    ctx.settings_row_depth = 0;
    ctx.settings_row_child_mask = 0;
    ctx.settings_row_titles = @splat(.empty);
    ctx.overflow_source = null;
    ctx.build_zones.len = 0;
    ctx.build_zones.dropped = 0;
    ctx.extras = .{};
    ctx.copy_failed = ctx.copy_failed_next;
    ctx.copy_failed_next = null;
    ctx.drag_id_count = 0;
    ctx.scroll_entry_count = 0;
    ctx.scroll_viewport = null;
    ctx.scroll_viewport_count = 0;
    ctx.caret_owner = .none;
    ctx.refresh_source = null;
    ctx.redo = false;
    ctx.wake_at_ms = null;
    ctx.clay_error = null;
    ctx.clay_error_count = 0;
    ctx.clay_error_text_len = 0;
    ctx.tabs.begin_frame();
    ctx.window.begin_frame();
    ctx.pointer_focus.clearRetainingCapacity();
    ctx.tags.clearRetainingCapacity();
    ctx.layer = .page;
    ctx.layer_stack.clearRetainingCapacity();
    ctx.layer_ids.clearRetainingCapacity();
    ctx.probes.clearRetainingCapacity();
    ctx.motion_scope = .probes;
    ctx.menu_open_prev = ctx.menu_open_now;
    ctx.menu_open_now = false;

    const events = input.events.events.items;
    if (events.len > ctx.options.events_max) return error.EventListFull;
    ctx.events.appendSliceAssumeCapacity(events);
    // The events' spans index the frame's text from its start.
    ctx.text.appendSliceBounded(input.events.bytes.items) catch return error.TextFull;
    ctx.composing_at_begin = ctx.composition_len > 0;
    ctx.focus_at_begin = ctx.focus;
    if (input.pointer_position) |pos| ctx.pointer_position = pos;
    for (events) |event| {
        switch (event.data) {
            .mouse => |mouse| {
                ctx.pointer_position = mouse.position;
                ctx.mods = mouse.mods;
                if (mouse.button == .left) ctx.pointer_down = mouse.action == .press;
                if (mouse.action == .press) ctx.tabs.visible = false;
                if (mouse.button == .left and mouse.action == .press) {
                    ctx.pointer_focus.appendAssumeCapacity(.{ .position = mouse.position });
                }
            },
            .motion => |motion| {
                ctx.pointer_position = motion.position;
                ctx.mods = motion.mods;
            },
            .wheel => |wheel| ctx.pointer_position = wheel.position,
            .pinch => |pinch| ctx.pointer_position = pinch.position,
            .compose => |compose| {
                ctx.set_composition(input.events.text(compose.text), compose.cursor);
            },
            .key => |key| {
                ctx.mods = key.mods;
                if (key.text.len > 0) ctx.composition_len = 0;
            },
            .focus_gained => ctx.window_focused = true,
            .focus_lost => {
                ctx.window_focused = false;
                ctx.mods = .none;
            },
            .paste, .drop, .resize, .wake => {},
        }
    }

    // Keep the layout ancestry available even before this frame opens the target.
    std.mem.swap(@TypeOf(ctx.ids), &ctx.ids, &ctx.previous_ids);
    ctx.ids.clearRetainingCapacity();
    ctx.views.begin_frame(ctx, &input);
    ctx.metrics = input.metrics;
    ctx.support_hover = input.support_hover;
    ctx.tooltip_request = null;
    ctx.measure = input.measure;
    ctx.now_ms = input.now_ms;
    ctx.title_inset = input.title_inset;
    ctx.in_frame = true;
    switch (ctx.options.backend) {
        .levi => {
            ctx.measure_generation = input.measure.generation;
            ctx.levi_frame.?.begin_frame(input.metrics, input.measure.generation);
        },
        .clay => {
            clay.Clay_SetCurrentContext(ctx.clay_context);
            clay.Clay_SetLayoutDimensions(.{
                .width = input.metrics.size.width,
                .height = input.metrics.size.height,
            });
            clay.Clay_SetMeasureTextFunction(measure_text, ctx);
            // Clay keeps the measure of a text across frames: a new measure drops them.
            if (input.measure.generation != ctx.measure_generation) {
                clay.Clay_ResetMeasureTextCache();
                ctx.measure_generation = input.measure.generation;
            }
            const pointer = ctx.pointer_position;
            clay.Clay_SetPointerState(.{ .x = pointer.x, .y = pointer.y }, ctx.pointer_down);
            // Retire unused clip containers before Clay reuses the previous layout's storage.
            // The app owns scrolling; give Clay neither drag nor wheel input.
            clay.Clay_UpdateScrollContainers(false, .{ .x = 0, .y = 0 }, 0);
            clay.Clay_BeginLayout();
        },
    }
}

/// Ends a frame: Clay computes the layout, and the frame holds its commands. The frame stays
/// valid until the next `begin`.
/// The probes of a frame read the boxes of the frame before it. An element that is new in this
/// frame, or a probed box that moved, has no probe at its place now: each pointer move draws
/// until a frame reads the pointer again.
fn settle_probes(ctx: *Context) void {
    assert(!ctx.in_frame);
    if (ctx.motion_scope == .all) return;
    var declared = ctx.ids.keyIterator();
    while (declared.next()) |id| {
        if (ctx.previous_ids.contains(id.*)) continue;
        ctx.motion_scope = .all;
        return;
    }
    for (ctx.probes.items) |item| {
        const probed = switch (item) {
            .target => |target| target,
            .box, .track => continue,
        };
        if (probed.id == .none) continue;
        const now = ctx.target_of(probed.id) orelse continue;
        if (std.meta.eql(now.box, probed.box)) continue;
        ctx.motion_scope = .all;
        return;
    }
}

fn export_motion_filter(ctx: *Context) void {
    assert(!ctx.in_frame);
    ctx.hover_rects_buf.clearRetainingCapacity();
    ctx.track_rects_buf.clearRetainingCapacity();
    var all = ctx.motion_scope == .all or ctx.capture != .none or ctx.pointer_down or
        ctx.drag.owner != .none or ctx.menu_open_now;
    if (!all) {
        for (ctx.probes.items) |item| switch (item) {
            .target => |target| {
                const box = if (target.clip) |clip|
                    rect_intersect(target.box, clip)
                else
                    target.box;
                if (box.width > 0 and box.height > 0) {
                    if (ctx.hover_rects_buf.items.len == ctx.hover_rects_buf.capacity) {
                        all = true;
                        break;
                    }
                    ctx.hover_rects_buf.appendAssumeCapacity(box);
                }
            },
            .box => |box| {
                if (box.width > 0 and box.height > 0) {
                    if (ctx.hover_rects_buf.items.len == ctx.hover_rects_buf.capacity) {
                        all = true;
                        break;
                    }
                    ctx.hover_rects_buf.appendAssumeCapacity(box);
                }
            },
            .track => |box| {
                if (box.width > 0 and box.height > 0) {
                    if (ctx.track_rects_buf.items.len == ctx.track_rects_buf.capacity) {
                        all = true;
                        break;
                    }
                    ctx.track_rects_buf.appendAssumeCapacity(box);
                }
            },
        };
    }
    if (!all) {
        for (ctx.occluders.items) |occ| {
            if (occ.box.width > 0 and occ.box.height > 0) {
                if (ctx.hover_rects_buf.items.len == ctx.hover_rects_buf.capacity) {
                    all = true;
                    break;
                }
                ctx.hover_rects_buf.appendAssumeCapacity(occ.box);
            }
        }
    }
    if (!all and (ctx.tooltip_state.phase == .visible or ctx.tooltip_state.phase == .closing)) {
        const tip = ctx.tooltip_state.tip_box;
        if (tip.width > 0 and tip.height > 0) {
            if (ctx.hover_rects_buf.items.len == ctx.hover_rects_buf.capacity) {
                all = true;
            } else {
                ctx.hover_rects_buf.appendAssumeCapacity(tip);
            }
        }
    }
    ctx.motion_all_flag = all;
}

fn rect_intersect(a: Rect, b: Rect) Rect {
    const x = @max(a.x, b.x);
    const y = @max(a.y, b.y);
    return .{
        .x = x,
        .y = y,
        .width = @max(0, @min(a.x + a.width, b.x + b.width) - x),
        .height = @max(0, @min(a.y + a.height, b.y + b.height) - y),
    };
}
pub fn end(ctx: *Context) (Error || error{LayoutFailed})!Frame {
    return end_observed(ctx, {});
}

/// The optional observer measures the solver call, not the conversion of its commands.
pub fn end_observed(ctx: *Context, observer: anytype) (Error || error{LayoutFailed})!Frame {
    assert(ctx.in_frame);
    assert(ctx.scope.items.len == 0);
    assert(ctx.layer_stack.items.len == 0);
    tips.finish(ctx) catch |err| {
        cancel(ctx);
        return err;
    };
    end_focus(ctx);
    defer ctx.measure = null;
    const start = if (@TypeOf(observer) != void) observer.zone_start() else {};
    var clay_commands: clay.RenderCommandArray = .{
        .capacity = 0,
        .length = 0,
        .internal_array = null,
    };
    switch (ctx.options.backend) {
        .levi => ctx.levi_frame.?.solve(ctx),
        .clay => clay_commands = clay.Clay_EndLayout(0),
    }
    if (@TypeOf(observer) != void) observer.zone_end(.clay, start);
    ctx.in_frame = false;
    ctx.store.sweep();
    ctx.frame_index += 1;
    errdefer ctx.views.cancel();
    if (ctx.clay_error_count > 0) return error.LayoutFailed;

    ctx.views.boxes.clearRetainingCapacity();
    ctx.occluders.clearRetainingCapacity();
    for (ctx.layer_ids.items) |entry| {
        const box = ctx.box_of(entry.id) orelse continue;
        if (entry.anchor) |anchor| anchor.settle(ctx, box);
        ctx.occluders.appendAssumeCapacity(.{
            .box = box,
            .layer = entry.layer,
            .mode = entry.mode,
        });
    }
    place_caret(ctx);

    var hints: command.ScrollHints = .{};
    switch (ctx.options.backend) {
        .levi => try ctx.levi_frame.?.emit_commands(ctx, &hints),
        .clay => {
            const length: usize = @intCast(clay_commands.length);
            if (length > ctx.options.commands_max) return error.CommandsFull;
            var viewport_boxes: [command.ScrollHints.MAX_REGIONS]?Rect = @splat(null);
            var viewport_offsets: [command.ScrollHints.MAX_REGIONS]f32 = @splat(0);
            var viewport_added: [command.ScrollHints.MAX_REGIONS]bool = @splat(false);
            var viewport_count: usize = 0;
            if (ctx.scroll_viewport_count > 0) {
                for (ctx.scroll_viewports[0..ctx.scroll_viewport_count]) |v| {
                    viewport_boxes[viewport_count] = ctx.box_of(v.id);
                    viewport_offsets[viewport_count] = v.offset_y;
                    viewport_count += 1;
                }
            } else if (ctx.scroll_viewport) |v| {
                viewport_boxes[0] = ctx.box_of(v.id);
                viewport_offsets[0] = v.offset_y;
                viewport_count = 1;
            }
            for (0..length) |index| {
                const source = &clay_commands.internal_array.?[index];
                if (try view.draw_marker(ctx, source)) continue;
                if (try Canvas.draw_marker(ctx, source)) continue;
                var item = convert(ctx, source) orelse continue;
                if (item.kind == .scissor_start and item.data == .none) {
                    clip_floating_root(
                        ctx,
                        clay_commands.internal_array.?[index + 1 .. length],
                        &item.box,
                    );
                }
                if (ctx.shadows and item.kind == .rectangle and item.data != .none and
                    ctx.data.items[@backingInt(item.data)].popup_shadow)
                {
                    const scale = ctx.metrics.line / 20;
                    const toast = item.z == Layer.toast.z() and ctx.metrics.unit == .pixel;
                    const offset_y: f32 = if (toast) 2 else 6;
                    var shadow = item;
                    shadow.kind = .{ .custom = .{ .popup_shadow = .{
                        .color = .{ .a = if (toast) 64 else 110 },
                        .radius = item.kind.rectangle.radius,
                        .blur = @as(f32, if (toast) 4 else 12) * scale,
                        .offset_y = if (ctx.metrics.unit == .cell) 1 else offset_y * scale,
                    } } };
                    if (ctx.commands.items.len >= ctx.options.commands_max) {
                        return error.CommandsFull;
                    }
                    ctx.commands.appendAssumeCapacity(shadow);
                }
                if (ctx.commands.items.len >= ctx.options.commands_max) return error.CommandsFull;
                ctx.commands.appendAssumeCapacity(item);
                if (item.kind == .scissor_start) {
                    for (0..viewport_count) |slot| {
                        if (viewport_added[slot]) continue;
                        if (viewport_boxes[slot]) |box| {
                            if (std.meta.eql(box, item.box)) {
                                hints.add(.{ .box = box, .offset_y = viewport_offsets[slot] });
                                viewport_added[slot] = true;
                            }
                        }
                    }
                }
                if (item.kind != .text or item.data == .none) continue;
                if (ctx.data.items[@backingInt(item.data)].shine) |sweep| {
                    const left = sweep.left(item.box.width);
                    if (left >= item.box.width or left + sweep.width <= 0) continue;
                    var overlay = item;
                    overlay.kind = .{ .custom = .{ .shimmer = .{
                        .sweep = sweep,
                        .text = item.kind.text.text,
                        .base = item.kind.text.color,
                        .peak = ctx.options.theme.rgba(.strong),
                    } } };
                    if (ctx.commands.items.len == ctx.options.commands_max) {
                        return error.CommandsFull;
                    }
                    ctx.commands.appendAssumeCapacity(overlay);
                }
            }
        },
    }
    try view.finish_frame(ctx);
    settle_probes(ctx);
    export_motion_filter(ctx);
    ctx.scroll_claim_count = 0;
    for (ctx.scroll_entries[0..ctx.scroll_entry_count]) |entry| {
        const target = ctx.target_of(entry.wheel_id) orelse continue;
        ctx.scroll_claims[ctx.scroll_claim_count] = .{
            .id = entry.id,
            .depth = entry.depth,
            .layer = entry.layer,
            .box = target.box,
            .clip = target.clip,
            .can_up = entry.can_up,
            .can_down = entry.can_down,
            .can_left = entry.can_left,
            .can_right = entry.can_right,
        };
        ctx.scroll_claim_count += 1;
    }
    for (ctx.drag_ids[0..ctx.drag_id_count]) |id| {
        if (ctx.box_of(id)) |box| ctx.extras.drag.add(box);
    }
    // Pair the final command stream, including expanded views. Snapshots keep no frame links.
    if (ctx.metrics.unit == .pixel) pair_surfaces(
        ctx.commands.items,
        ctx.surfaces[0..ctx.data.items.len],
        ctx.surface_clips,
    );
    return .{
        .metrics = ctx.metrics,
        .commands = ctx.commands.items,
        .shapes = ctx.canvas.shapes.items,
        .shape_points = ctx.canvas.points.items,
        .data = ctx.data.items,
        .text = ctx.text.items,
        .extras = ctx.extras,
        .scroll_hints = hints,
        .motion_filter = ctx.motion_filter(),
        .source = ctx.options.theme.source,
        .caret_color = ctx.options.theme.rgba(.text),
        .refresh = ctx.refresh_source,
        .wake_at_ms = ctx.wake_at_ms,
        .duplicate_source = ctx.duplicate_source,
        .nested_settings_row_source = ctx.nested_settings_row_source,
        .unnamed_toggle_source = ctx.unnamed_toggle_source,
        .layout_nodes = ctx.layout_element_count(),
    };
}

/// A caret set relative to its owner goes to the owner's box in this frame's layout; an owner
/// not in the layout drops it.
fn place_caret(ctx: *Context) void {
    if (ctx.caret_owner == .none) return;
    if (ctx.extras.caret) |*caret| {
        if (ctx.box_of(ctx.caret_owner)) |box| {
            caret.box.x += box.x;
            caret.box.y += box.y;
        } else {
            ctx.extras.caret = null;
        }
    }
}

/// The end of the frame for the focus and the capture, after every element: a focus event that
/// no element took clears the focus; the stops and the unused Tab, Shift+Tab and Escape move it;
/// a capture of an element that is not drawn, or with no element to take the release, ends.
fn end_focus(ctx: *Context) void {
    const before = ctx.focus;
    for (ctx.pointer_focus.items) |item| {
        if (!item.handled) ctx.focus = .none;
    }
    ctx.focus = ctx.tabs.drop_missing(ctx.focus);
    for (ctx.events.items) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            .mouse => |mouse| {
                if (mouse.button == .left and mouse.action == .release) ctx.capture = .none;
                continue;
            },
            else => continue,
        };
        if (key.mods.ctrl or key.mods.alt or key.mods.super) continue;
        const tab_key: focus_file.TabKey = switch (key.code) {
            .tab => if (key.mods.shift) .shift_tab else .tab,
            .escape => .escape,
            else => continue,
        };
        if (ctx.tabs.key(ctx.focus, tab_key)) |next| {
            event.handled = true;
            ctx.focus = next;
        }
    }
    ctx.tabs.finish(ctx.focus);
    if (ctx.capture != .none and !ctx.ids.contains(ctx.capture)) ctx.capture = .none;
    if (ctx.capture != ctx.drag.owner or ctx.drag.phase == .released) ctx.drag = .{};
    // The new focus look shows in the next frame.
    if (ctx.focus != before) ctx.refresh(@src());
    // A composition belongs to the input that had the focus.
    if (ctx.focus != ctx.focus_at_begin) ctx.composition_len = 0;
}

/// Ends a frame that an element call left with an error: closes the open elements and drops
/// the layout.
pub fn cancel(ctx: *Context) void {
    assert(ctx.in_frame);
    ctx.views.cancel();
    ctx.layer_stack.clearRetainingCapacity();
    ctx.layer = .page;
    while (ctx.scope.items.len > 0) ctx.close();
    switch (ctx.options.backend) {
        .levi => ctx.levi_frame.?.cancel(),
        .clay => _ = clay.Clay_EndLayout(0),
    }
    ctx.in_frame = false;
    ctx.measure = null;
}

/// Ends the build of a frame that ran out of elements and keeps the frame open for `end`:
/// closes the open elements and drops this frame's view recordings, which can be partial.
/// The elements built before the overflow draw; no tooltip opens, as it needs elements.
pub fn close_overflowed(ctx: *Context) void {
    assert(ctx.in_frame);
    ctx.views.abandon();
    ctx.layer_stack.clearRetainingCapacity();
    ctx.layer = .page;
    ctx.tooltip_request = null;
    while (ctx.scope.items.len > 0) ctx.close();
    assert(ctx.views.closing_depth == 0);
}

fn rgba(color: clay.Color) command.Rgba {
    return .{
        .r = @intFromFloat(color.r),
        .g = @intFromFloat(color.g),
        .b = @intFromFloat(color.b),
        .a = @intFromFloat(color.a),
    };
}

/// A uniform border belongs under its own filled surface, not over the children. Keep the
/// semantic commands (also used by the inspector) and bind the two native draws. Clay gives
/// a distinct DataIndex to each box even when coordinates and element bounds coincide.
fn pair_surfaces(commands: []Command, slots: []PendingSurface, clips: []u32) void {
    const none = std.math.maxInt(u32);
    @memset(slots, .{ .rectangle = none, .clip = none });
    var depth: usize = 0;
    for (commands, 0..) |*item, i| {
        const index: u32 = @intCast(i);
        switch (item.kind) {
            .scissor_start => {
                if (depth < clips.len) clips[depth] = index;
                depth += 1;
            },
            .scissor_end => depth -|= 1,
            .rectangle, .border => {
                if (item.data == .none or depth > clips.len) continue;
                const slot = &slots[@backingInt(item.data)];
                const clip = if (depth == 0) none else clips[depth - 1];
                if (item.kind == .rectangle) {
                    if (item.kind.rectangle.color.a != 0) {
                        slot.* = .{ .rectangle = index, .clip = clip };
                    }
                    continue;
                }
                const border = item.kind.border;
                const w = border.width;
                // A fill under a dashed border would show in its gaps.
                if (border.dash != null) continue;
                if (border.color.a == 0 or w.left == 0 or w.left != w.right or
                    w.left != w.top or w.left != w.bottom) continue;
                if (slot.rectangle == none or slot.clip != clip) continue;
                const fill = &commands[slot.rectangle];
                if (fill.z != item.z or !std.meta.eql(fill.box, item.box)) continue;
                // Do not put a translucent stroke under a translucent interior.
                if (fill.kind.rectangle.color.a < 255 and border.color.a < 255) continue;
                fill.surface_distance = index - slot.rectangle;
                item.surface_distance = fill.surface_distance;
                slot.rectangle = none;
            },
            else => {},
        }
    }
}

test "cap ink: a size-only renderer does not report the line box as ink" {
    const SizeOnly = struct {
        pub fn measure_text(_: *@This(), _: TextRole, _: []const u8) Size {
            return .{ .width = 0, .height = 20 };
        }
    };
    var measure: SizeOnly = .{};
    try std.testing.expect(MeasureText.of(&measure).cap_function == null);
}

test "surface pairing: equal sibling bounds do not join owners or clip scopes" {
    const box: Rect = .{ .width = 12, .height = 12 };
    const fill: Command.Kind = .{ .rectangle = .{ .color = .{ .a = 255 } } };
    const border: Command.Kind = .{ .border = .{
        .color = .{ .a = 255 },
        .width = .{ .left = 1, .right = 1, .top = 1, .bottom = 1 },
    } };
    const clip: Command.Kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } };
    const a: DataIndex = @fromBackingInt(0);
    const b: DataIndex = @fromBackingInt(1);
    var commands = [_]Command{
        .{ .box = box, .kind = clip },
        .{ .box = box, .kind = fill, .data = a },
        .{ .box = box, .kind = border, .data = b },
        .{ .box = .{}, .kind = .scissor_end },
        .{ .box = box, .kind = clip },
        .{ .box = box, .kind = border, .data = a },
        .{ .box = box, .kind = fill, .data = b },
        .{ .box = box, .kind = border, .data = b },
        .{ .box = .{}, .kind = .scissor_end },
    };
    var slots: [2]PendingSurface = undefined;
    var clips: [1]u32 = undefined;
    pair_surfaces(&commands, &slots, &clips);
    for (commands, [_]u32{ 0, 0, 0, 0, 0, 0, 1, 1, 0 }) |item, distance| {
        try std.testing.expectEqual(distance, item.surface_distance);
    }
}

fn image_data(
    ctx: *const Context,
    render: clay.ImageRenderData,
    box: *Rect,
) command.Image {
    // Clay carries an encoded frame index, never a pointer to an image or its bytes.
    const encoded = @intFromPtr(render.image_data);
    if (encoded > 0 and encoded <= ctx.data.items.len) {
        if (ctx.data.items[encoded - 1].image) |image| {
            var payload = image.payload;
            if (payload.fallback) |*fallback| fallback.box = box.*;
            if (image.box) |dest| {
                box.* = .{
                    .x = box.x + dest.x,
                    .y = box.y + dest.y,
                    .width = dest.width,
                    .height = dest.height,
                };
            }
            return payload;
        }
    }
    return .{ .color = rgba(render.background_color) };
}

pub fn ink_slot_of(ctx: *const Context, data: UserData, box: Rect) ?command.InkSlot {
    return ink_slot(ctx, data, box);
}

fn ink_slot(ctx: *const Context, data: UserData, box: Rect) ?command.InkSlot {
    if (ctx.metrics.unit == .cell) return null;
    switch (data.ink_anchor) {
        .none => return null,
        .input, .input_mask => |id| {
            const field = ctx.box_of(id) orelse return null;
            // The bullet ink sits high on the dense grid. Snap the half-point correction
            // to a device pixel so it does not move the already centered 1x ink.
            const bias = if (data.ink_anchor == .input_mask)
                ctx.metrics.pixel_padding(@floor(ctx.metrics.density / 2))
            else
                0;
            return .{ .offset_y = field.y - box.y + bias, .height = field.height };
        },
        .adjacent_text => |anchor| {
            const text = ctx.box_of(anchor.id) orelse return null;
            return .{
                .offset_y = text.y - box.y,
                .height = anchor.line_height,
                .kind = anchor.kind,
                .center = anchor.center,
            };
        },
        .box => |id| {
            const target = ctx.box_of(id) orelse return null;
            return .{ .offset_y = target.y - box.y, .height = target.height, .center = .middle };
        },
    }
}

/// Clay clips a floating root to the box of its clip element alone, which can reach past an
/// outer viewport (a bar attached to a box that the timeline cuts would paint over the status
/// bar). Cut the scissor to the clips around that element too, as `target_of` does for hits.
/// `rest` holds the commands after the scissor; the first with user data is in the root.
fn clip_floating_root(ctx: *const Context, rest: []const clay.RenderCommand, box: *Rect) void {
    assert(!ctx.in_frame);
    const inside: Id = for (rest) |*next| {
        if (next.command_type == .scissor_end) return;
        const index = decode(next.user_data);
        if (index != .none) break ctx.data.items[@backingInt(index)].id;
    } else return;
    var current = inside;
    for (0..ctx.options.depth_max) |_| {
        const decl = ctx.ids.getPtr(current) orelse return;
        current = decl.clip_parent;
        if (current == .none) return;
        const ancestor = ctx.ids.getPtr(current) orelse return;
        if (!ancestor.clip_x and !ancestor.clip_y) continue;
        const target = ctx.target_of(current) orelse return;
        if (!std.meta.eql(target.box, box.*)) continue;
        const visible = target.clip orelse return;
        box.* = visible;
        return;
    }
}

fn convert(ctx: *const Context, source: *const clay.RenderCommand) ?Command {
    const index = decode(source.user_data);
    const data: UserData = if (index == .none) .{} else ctx.data.items[@backingInt(index)];
    const theme = &ctx.options.theme;
    const render = &source.render_data;
    const clay_box = source.bounding_box;
    var box: Rect = .{
        .x = clay_box.x,
        .y = clay_box.y,
        .width = clay_box.width,
        .height = clay_box.height,
    };
    const kind: Command.Kind = switch (source.command_type) {
        .none => return null,
        .rectangle => .{ .rectangle = .{
            .color = color: {
                var fill = data.fill_override orelse theme.rgba(data.color);
                fill.a = @min(fill.a, data.fill_alpha_max);
                break :color fill;
            },
            .radius = render.rectangle.corner_radius.top_left,
            .square_bottom = render.rectangle.corner_radius.top_left >
                render.rectangle.corner_radius.bottom_left,
            .join_radius = if (data.join == .none) 0 else ctx.metrics.radius(.inner),
            .flush_left = if (data.join == .flush_left) ctx.metrics.radius(.card) else 0,
        } },
        .border => .{ .border = .{
            .color = data.border_override orelse theme.rgba(data.border_color),
            .width = .{
                .left = render.border.width.left,
                .right = render.border.width.right,
                .top = render.border.width.top,
                .bottom = render.border.width.bottom,
            },
            .radius = render.border.corner_radius.top_left,
            .dash = data.border_dash,
        } },
        .text => painted: {
            var color = data.ink_override orelse theme.text_rgba(data.color, data.code);
            color.a = @intCast(@divTrunc(@as(u16, color.a) * data.text_opacity + 127, 255));
            break :painted .{ .text = .{
                .text = ctx.span_of(render.text.string_contents),
                .color = color,
                .ink_slot = ink_slot(ctx, data, box),
            } };
        },
        .image => .{ .image = image_data(ctx, render.image, &box) },
        .scissor_start => .{ .scissor_start = .{
            .horizontal = render.clip.horizontal,
            .vertical = render.clip.vertical,
        } },
        .scissor_end => .scissor_end,
        .overlay_color_start => .{ .overlay_start = .{ .color = rgba(render.overlay_color.color) } },
        .overlay_color_end => .overlay_end,
        .custom => .{ .custom = if (data.composer_hill) |hill|
            .{ .composer_hill = hill }
        else
            .{ .color = rgba(render.custom.background_color) } },
    };
    if (kind == .rectangle and data.snap_fill_origin) {
        box.x = @round(box.x);
        box.y = @round(box.y);
    }
    if (kind == .rectangle or kind == .border) {
        const inset = @min(data.paint_inset_y, box.height / 2);
        box.y += inset;
        box.height -= 2 * inset;
    }
    return .{
        .box = box,
        .z = source.z_index,
        .data = index,
        .kind = kind,
    };
}
