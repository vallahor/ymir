//! The Clay C API that the ui layer uses (clay.h 0.14, pinned in build.zig.zon). The types are
//! extern structs with the C layout: a test compares their sizes and some offsets with the
//! numbers that ui/ymui/clay.c computes. The function names are the C symbols.

const std = @import("std");

pub const Context = opaque {};

pub const String = extern struct {
    is_statically_allocated: bool = false,
    length: i32 = 0,
    chars: ?[*]const u8 = null,
};

pub const StringSlice = extern struct {
    length: i32,
    chars: ?[*]const u8,
    base_chars: ?[*]const u8,
};

pub const Arena = extern struct {
    next_allocation: usize,
    capacity: usize,
    memory: ?[*]u8,
};

pub const Dimensions = extern struct { width: f32 = 0, height: f32 = 0 };
pub const Vector2 = extern struct { x: f32 = 0, y: f32 = 0 };
/// Each channel from 0 to 255, as Clay's convention.
pub const Color = extern struct { r: f32 = 0, g: f32 = 0, b: f32 = 0, a: f32 = 0 };
pub const BoundingBox = extern struct { x: f32 = 0, y: f32 = 0, width: f32 = 0, height: f32 = 0 };

pub const ElementId = extern struct {
    id: u32 = 0,
    offset: u32 = 0,
    base_id: u32 = 0,
    string_id: String = .{},
};

pub const CornerRadius = extern struct {
    top_left: f32 = 0,
    top_right: f32 = 0,
    bottom_left: f32 = 0,
    bottom_right: f32 = 0,
};

pub const LayoutDirection = enum(u8) { left_to_right, top_to_bottom };
pub const AlignX = enum(u8) { left, right, center };
pub const AlignY = enum(u8) { top, bottom, center };
pub const SizingType = enum(u8) { fit, grow, percent, fixed };

pub const ChildAlignment = extern struct { x: AlignX = .left, y: AlignY = .top };
pub const SizingMinMax = extern struct { min: f32 = 0, max: f32 = 0 };

pub const SizingAxis = extern struct {
    size: extern union { min_max: SizingMinMax, percent: f32 } = .{ .min_max = .{} },
    type: SizingType = .fit,
};

pub const Sizing = extern struct { width: SizingAxis = .{}, height: SizingAxis = .{} };

pub const Padding = extern struct { left: u16 = 0, right: u16 = 0, top: u16 = 0, bottom: u16 = 0 };

pub const LayoutConfig = extern struct {
    sizing: Sizing = .{},
    padding: Padding = .{},
    child_gap: u16 = 0,
    child_alignment: ChildAlignment = .{},
    layout_direction: LayoutDirection = .left_to_right,
};

pub const TextWrapMode = enum(u8) { words, newlines, none };
pub const TextAlignment = enum(u8) { left, center, right };

pub const TextElementConfig = extern struct {
    user_data: ?*anyopaque = null,
    text_color: Color = .{},
    font_id: u16 = 0,
    font_size: u16 = 0,
    letter_spacing: u16 = 0,
    line_height: u16 = 0,
    wrap_mode: TextWrapMode = .words,
    text_alignment: TextAlignment = .left,
};

pub const AspectRatioElementConfig = extern struct { aspect_ratio: f32 = 0 };
pub const ImageElementConfig = extern struct { image_data: ?*anyopaque = null };

pub const AttachPoint = enum(u8) {
    left_top,
    left_center,
    left_bottom,
    center_top,
    center_center,
    center_bottom,
    right_top,
    right_center,
    right_bottom,
};

pub const FloatingAttachPoints = extern struct { element: AttachPoint = .left_top, parent: AttachPoint = .left_top };
pub const PointerCaptureMode = enum(u8) { capture, passthrough };
pub const AttachTo = enum(u8) { none, parent, element_with_id, root };
pub const ClipTo = enum(u8) { none, attached_parent };

pub const FloatingElementConfig = extern struct {
    offset: Vector2 = .{},
    expand: Dimensions = .{},
    parent_id: u32 = 0,
    z_index: i16 = 0,
    attach_points: FloatingAttachPoints = .{},
    pointer_capture_mode: PointerCaptureMode = .capture,
    attach_to: AttachTo = .none,
    clip_to: ClipTo = .none,
};

pub const CustomElementConfig = extern struct { custom_data: ?*anyopaque = null };

pub const ClipElementConfig = extern struct {
    horizontal: bool = false,
    vertical: bool = false,
    child_offset: Vector2 = .{},
};

pub const BorderWidth = extern struct {
    left: u16 = 0,
    right: u16 = 0,
    top: u16 = 0,
    bottom: u16 = 0,
    between_children: u16 = 0,
};

pub const BorderElementConfig = extern struct { color: Color = .{}, width: BorderWidth = .{} };

/// The ui layer uses no Clay transition: the function pointers stay null.
pub const TransitionElementConfig = extern struct {
    handler: ?*const anyopaque = null,
    duration: f32 = 0,
    /// Clay_TransitionProperty, a plain C enum.
    properties: u32 = 0,
    interaction_handling: u8 = 0,
    enter: extern struct { set_initial_state: ?*const anyopaque = null, trigger: u8 = 0 } = .{},
    exit: extern struct {
        set_final_state: ?*const anyopaque = null,
        trigger: u8 = 0,
        sibling_ordering: u8 = 0,
    } = .{},
};

pub const ElementDeclaration = extern struct {
    layout: LayoutConfig = .{},
    background_color: Color = .{},
    overlay_color: Color = .{},
    corner_radius: CornerRadius = .{},
    aspect_ratio: AspectRatioElementConfig = .{},
    image: ImageElementConfig = .{},
    floating: FloatingElementConfig = .{},
    custom: CustomElementConfig = .{},
    clip: ClipElementConfig = .{},
    border: BorderElementConfig = .{},
    transition: TransitionElementConfig = .{},
    user_data: ?*anyopaque = null,
};

pub const TextRenderData = extern struct {
    string_contents: StringSlice,
    text_color: Color,
    font_id: u16,
    font_size: u16,
    letter_spacing: u16,
    line_height: u16,
};

pub const RectangleRenderData = extern struct { background_color: Color, corner_radius: CornerRadius };

pub const ImageRenderData = extern struct {
    background_color: Color,
    corner_radius: CornerRadius,
    image_data: ?*anyopaque,
};

pub const CustomRenderData = extern struct {
    background_color: Color,
    corner_radius: CornerRadius,
    custom_data: ?*anyopaque,
};

pub const ClipRenderData = extern struct { horizontal: bool, vertical: bool };
pub const OverlayColorRenderData = extern struct { color: Color };

pub const BorderRenderData = extern struct {
    color: Color,
    corner_radius: CornerRadius,
    width: BorderWidth,
};

pub const RenderData = extern union {
    rectangle: RectangleRenderData,
    text: TextRenderData,
    image: ImageRenderData,
    custom: CustomRenderData,
    border: BorderRenderData,
    clip: ClipRenderData,
    overlay_color: OverlayColorRenderData,
};

pub const ElementData = extern struct { bounding_box: BoundingBox, found: bool };

pub const RenderCommandType = enum(u8) {
    none,
    rectangle,
    border,
    text,
    image,
    scissor_start,
    scissor_end,
    overlay_color_start,
    overlay_color_end,
    custom,
};

pub const RenderCommand = extern struct {
    bounding_box: BoundingBox,
    render_data: RenderData,
    user_data: ?*anyopaque,
    id: u32,
    z_index: i16,
    command_type: RenderCommandType,
};

pub const RenderCommandArray = extern struct {
    capacity: i32,
    length: i32,
    internal_array: ?[*]RenderCommand,
};

pub const ErrorType = enum(u8) {
    text_measurement_function_not_provided,
    arena_capacity_exceeded,
    elements_capacity_exceeded,
    text_measurement_capacity_exceeded,
    duplicate_id,
    floating_container_parent_not_found,
    percentage_over_1,
    internal_error,
    unbalanced_open_close,
    hash_map_capacity_exceeded,
};

pub const ErrorData = extern struct {
    error_type: ErrorType,
    error_text: String,
    user_data: ?*anyopaque,
};

pub const ErrorHandler = extern struct {
    error_handler_function: ?*const fn (ErrorData) callconv(.c) void = null,
    user_data: ?*anyopaque = null,
};

pub const MeasureTextFunction = *const fn (
    text: StringSlice,
    config: *TextElementConfig,
    user_data: ?*anyopaque,
) callconv(.c) Dimensions;

pub extern fn Clay_MinMemorySize() u32;
/// Minimum arena bytes for a Clay context with explicit element and text-word limits.
pub extern fn ymui_clay_min_memory_size(max_elements: i32, max_measure_words: i32) usize;
/// Initializes a Clay context with explicit limits without leaking global defaults.
pub extern fn ymui_clay_initialize(
    arena: Arena,
    layout_dimensions: Dimensions,
    error_handler: ErrorHandler,
    max_elements: i32,
    max_measure_words: i32,
) ?*Context;
/// The arena bytes that `ymui_clay_clips_capacity` takes for `capacity` clip records.
pub extern fn ymui_clay_clips_bytes(capacity: i32) usize;
/// Replaces Clay's 100 clip records of the current context; false if the arena is short.
pub extern fn ymui_clay_clips_capacity(capacity: i32) bool;
pub extern fn Clay_CreateArenaWithCapacityAndMemory(capacity: usize, memory: ?*anyopaque) Arena;
pub extern fn Clay_SetPointerState(position: Vector2, pointer_down: bool) void;
pub extern fn Clay_Initialize(arena: Arena, layout_dimensions: Dimensions, error_handler: ErrorHandler) ?*Context;
pub extern fn Clay_GetCurrentContext() ?*Context;
pub extern fn Clay_SetCurrentContext(context: ?*Context) void;
pub extern fn Clay_UpdateScrollContainers(enable_drag_scrolling: bool, scroll_delta: Vector2, delta_time: f32) void;
pub extern fn Clay_SetLayoutDimensions(dimensions: Dimensions) void;
pub extern fn Clay_BeginLayout() void;
pub extern fn Clay_EndLayout(delta_time: f32) RenderCommandArray;
pub extern fn Clay_GetElementData(id: ElementId) ElementData;
pub extern fn Clay_ResetMeasureTextCache() void;
pub extern fn Clay_SetMeasureTextFunction(function: MeasureTextFunction, user_data: ?*anyopaque) void;
pub extern fn Clay__OpenElementWithId(id: ElementId) void;
pub extern fn Clay__ConfigureOpenElementPtr(declaration: *const ElementDeclaration) void;
pub extern fn Clay__CloseElement() void;
/// The layout elements (nodes) of the current Clay layout.
pub extern fn ymui_clay_layout_element_count() i32;
pub extern fn ymui_open_text(text: String, config: TextElementConfig) u32;

/// Sizes and offsets of the C types, in the order of the Zig list in the test below.
extern const ymui_clay_layout: [20]u32;

test "ymui clay: the Zig declarations have the C layout" {
    const zig_layout = [_]usize{
        @sizeOf(String),
        @sizeOf(ElementId),
        @sizeOf(SizingAxis),
        @sizeOf(LayoutConfig),
        @sizeOf(TextElementConfig),
        @sizeOf(FloatingElementConfig),
        @sizeOf(TransitionElementConfig),
        @sizeOf(ElementDeclaration),
        @sizeOf(RenderData),
        @sizeOf(RenderCommand),
        @sizeOf(RenderCommandArray),
        @sizeOf(ElementData),
        @sizeOf(ErrorData),
        @sizeOf(ErrorHandler),
        @offsetOf(ElementDeclaration, "clip"),
        @offsetOf(ElementDeclaration, "transition"),
        @offsetOf(ElementDeclaration, "user_data"),
        @offsetOf(RenderCommand, "user_data"),
        @offsetOf(RenderCommand, "command_type"),
        @offsetOf(TextElementConfig, "wrap_mode"),
    };
    for (zig_layout, ymui_clay_layout, 0..) |zig_value, c_value, index| {
        errdefer std.debug.print("layout entry {d}\n", .{index});
        try std.testing.expectEqual(@as(usize, c_value), zig_value);
    }
}
