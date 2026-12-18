//! The element declarations of the ui layer: what an element asks of the layout (sizing,
//! padding, alignment, floating, clipping, border, colors). `levi_frame.zig` maps them to Levi
//! styles.

pub const Dimensions = extern struct { width: f32 = 0, height: f32 = 0 };
pub const Vector2 = extern struct { x: f32 = 0, y: f32 = 0 };
/// Each channel from 0 to 255.
pub const Color = extern struct { r: f32 = 0, g: f32 = 0, b: f32 = 0, a: f32 = 0 };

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

pub const FloatingAttachPoints = extern struct {
    element: AttachPoint = .left_top,
    parent: AttachPoint = .left_top,
};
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
    user_data: ?*anyopaque = null,
};

/// A layout error that Levi records during a frame (`Context.record_layout_error`).
pub const LayoutError = enum(u8) {
    /// More elements than the Levi node capacity.
    elements_capacity_exceeded,
    /// The Levi solver ran out of its work stack.
    arena_capacity_exceeded,
    /// The Levi layout store ran out of slots.
    hash_map_capacity_exceeded,
    duplicate_id,
    floating_container_parent_not_found,
    percentage_over_1,
    unbalanced_open_close,
};
