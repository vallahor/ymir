//! Levi frame lowering and render-command emitter (L1 Core, docs/design/levi.md §2.2, §4).
//!
//! Owns a pre-allocated `levi.LayoutStore` and fixed per-frame record arenas so steady-state
//! frames perform zero heap allocations. Records every element opened/closed on `Context`,
//! lowers declarations to CSS-compliant `levi.Style` values, solves the main tree and floating
//! overlay roots iteratively via Levi, splits wrapped text into per-line `command.text` commands,
//! applies clip/scroll `child_offset` shifts outside Levi, and emits the `command.Command` stream
//! directly into `Context.commands`.

const std = @import("std");
const levi = @import("levi");
const layout_types = @import("layout_types.zig");
const metrics = @import("metrics.zig");
const event = @import("event.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const layer_file = @import("layer.zig");
const context = @import("context.zig");
const view = @import("view.zig");
const Canvas = @import("canvas.zig");

const assert = std.debug.assert;
const Context = context.Context;
const Id = id_file.Id;
const Rect = metrics.Rect;
const Size = metrics.Size;
const Span = event.Span;
const Command = command.Command;
const DataIndex = command.DataIndex;
const UserData = command.UserData;

pub const NONE: u32 = std.math.maxInt(u32);
const NONE_U16: u16 = std.math.maxInt(u16);
const ROOT_NODE: u32 = 0;
const ROOT_ID_PATH: u64 = 0x594d_5549_524f_4f54; // "YMUIROOT"

pub const NodeKind = enum(u3) {
    root,
    container,
    text,
    view_marker,
    subtree_marker,
};

const NodeFlags = bitpack struct(u16) {
    kind: NodeKind = .container,
    has_image: bool = false,
    clip_x: bool = false,
    clip_y: bool = false,
    is_floating_root: bool = false,
    is_row: bool = false,
    square_bottom: bool = false,
    has_fast_text: bool = false,
    text_wrap: u2 = 0,
    text_align: u2 = 0,
    has_rec_hook: bool = false,
    _pad: u1 = 0,
};

const Node = struct {
    id: Id = .none,
    slot: levi.SlotId = .none,
    data_index: DataIndex = .none,

    parent_node: u32 = NONE,
    first_child: u32 = NONE,
    last_child: u32 = NONE,
    next_sibling: u32 = NONE,
    child_count: u32 = 0,

    // Paint & text metadata kept compact for cache locality.
    bg_rgba: command.Rgba = .{},
    overlay_rgba: command.Rgba = .{},
    radius_tl: f32 = 0,

    text_span: Span = .empty,
    text_w: f32 = 0,
    text_min_w: f32 = 0,
    text_line_h: f32 = 0,
    text_min_lines: u32 = 0,

    extra_idx: u16 = NONE_U16,
    float_idx: u16 = NONE_U16,
    flags: NodeFlags = .{},
    view_slot: u8 = 0,

    inline fn kind(self: Node) NodeKind {
        return self.flags.kind;
    }

    inline fn text_wrap(self: Node) layout_types.TextWrapMode {
        return @fromBackingInt(@as(u8, self.flags.text_wrap));
    }

    inline fn text_align(self: Node) layout_types.TextAlignment {
        return @fromBackingInt(@as(u8, self.flags.text_align));
    }
};

/// Cold per-node container payload (only allocated for nodes with borders, scroll offsets, or
/// custom paint hooks).
const NodeExtra = struct {
    custom_data: ?*anyopaque = null,
    border: layout_types.BorderElementConfig = .{},
    clip_offset: [2]f32 = .{ 0, 0 },
    child_gap: u16 = 0,
};

/// Cold payload for floating overlay roots (typically 1..16 per frame).
const FloatRecord = struct {
    layout: layout_types.LayoutConfig = .{},
    floating: layout_types.FloatingElementConfig = .{},
    aspect_ratio: f32 = 0,
    children_start: u32 = 0,
    children_len: u32 = 0,
};

const OpenFrame = struct {
    node_idx: u32,
    id_path: u64 = 0,
    child_slots_start: u32,
    layout: layout_types.LayoutConfig,
    aspect_ratio: f32,
    is_row: bool,
    cross_aligned: bool,
    clip_x: bool,
    clip_y: bool,
    definite_w: bool,
    definite_h: bool,
    is_floating: bool,
    z_index: i16,
};

const RootEntry = struct {
    node_idx: u32,
    z_index: i16,
    decl_order: u32,
    is_floating: bool,
};

const RectWalkFrame = struct {
    node_idx: u32,
    next_child: u32,
    origin_x: f32,
    origin_y: f32,
};

const EmitWalkFrame = struct {
    node_idx: u32,
    next_child: u32,
    entered: bool,
    emitted_overlay: bool,
    emitted_scissor: bool,
    clip_rect: Rect,
};

const SlotBox = struct {
    rect: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    id: u64 = 0,
    gen: u32 = 0,
    _pad: u32 = 0,
};

const EmptyFloatBox = struct {
    id: Id,
    rect: Rect,
};

const MeasureBridge = struct {
    frame: *const LeviFrame,
    ctx: *const Context,
};

const ScrollViewportState = struct {
    boxes: [command.ScrollHints.MAX_REGIONS]?Rect = @splat(null),
    offsets: [command.ScrollHints.MAX_REGIONS]f32 = @splat(0),
    added: [command.ScrollHints.MAX_REGIONS]bool = @splat(false),
    count: usize = 0,
};

pub const LeviFrame = struct {
    store: levi.LayoutStore,
    nodes: []Node,
    extras: []NodeExtra,
    floats: []FloatRecord,
    node_rects: []Rect,
    node_short_ids: []u32,
    slot_stack: []levi.SlotId,
    float_children: []levi.SlotId,
    open_stack: []OpenFrame,
    roots: []RootEntry,
    rect_walk_stack: []RectWalkFrame,
    emit_walk_stack: []EmitWalkFrame,
    slot_boxes: []SlotBox,
    slot_box_hi: usize = 0,
    empty_float_boxes: []EmptyFloatBox,
    empty_float_boxes_len: u32 = 0,
    box_gen: u32 = 0,

    nodes_len: u32 = 0,
    extras_len: u32 = 0,
    floats_len: u32 = 0,
    slot_stack_len: u32 = 0,
    float_children_len: u32 = 0,
    open_depth: u32 = 0,
    roots_len: u32 = 0,
    last_element_count: u32 = 0,
    capacity: u32 = 0,
    depth_max: u32 = 0,
    viewport: Size = .{ .width = 0, .height = 0 },
    env: levi.LayoutEnv = .{},
    measure_gen: u32 = 0,
    snap_enabled: bool = false,
    has_error: bool = false,

    pub fn init(
        gpa: std.mem.Allocator,
        elements_cap: u32,
        depth_max: u32,
    ) error{OutOfMemory}!LeviFrame {
        const cap = @max(elements_cap, 32);
        const nodes_cap: usize = @as(usize, cap) + 4;
        const extras_cap: usize = @min(@max(@as(usize, cap) / 2, 256), NONE_U16);
        const depth_cap: usize = @as(usize, depth_max) + 8;
        const roots_cap: usize = @min(@max(@as(usize, cap) / 4, 256), NONE_U16);
        const float_children_cap: usize = @max(@as(usize, cap) / 4, 512);

        const cfg: levi.StoreConfig = .{
            .slot_capacity = cap,
            .children_capacity = @max(cap * 2, 256),
            .box_cold_capacity = @max(cap / 2, 256),
            .grid_cold_capacity = 16,
            .grid_track_pool_capacity = 32,
            .grid_repeat_pool_capacity = 16,
            .overflow_sizes_capacity = @max(cap / 8, 256),
            .cache_overflow_capacity = 512,
            .measure_cache_capacity = 512,
            .work_stack_cap = @max(depth_cap + 64, levi.INITIAL_WORK_STACK_CAP),
            .round_stack_cap = 32,
            .flex_items_cap = @max(@min(cap + 64, 4096), 1024),
            .flex_lines_cap = @max(@as(u32, @intCast(depth_cap)) * 2, 256),
            .grid_items_cap = 32,
            .grid_tracks_scratch_cap = 32,
            .grid_occ_words_cap = 16,
            .oof_queue_cap = 64,
        };

        var store = try levi.LayoutStore.init(gpa, cfg);
        errdefer store.deinit(gpa);
        const nodes = try gpa.alloc(Node, nodes_cap);
        errdefer gpa.free(nodes);
        const extras = try gpa.alloc(NodeExtra, extras_cap);
        errdefer gpa.free(extras);
        const floats = try gpa.alloc(FloatRecord, roots_cap);
        errdefer gpa.free(floats);
        const node_rects = try gpa.alloc(Rect, nodes_cap);
        errdefer gpa.free(node_rects);
        const node_short_ids = try gpa.alloc(u32, nodes_cap);
        errdefer gpa.free(node_short_ids);
        const slot_stack = try gpa.alloc(levi.SlotId, nodes_cap);
        errdefer gpa.free(slot_stack);
        const float_children = try gpa.alloc(levi.SlotId, float_children_cap);
        errdefer gpa.free(float_children);
        const open_stack = try gpa.alloc(OpenFrame, depth_cap);
        errdefer gpa.free(open_stack);
        const roots = try gpa.alloc(RootEntry, roots_cap);
        errdefer gpa.free(roots);
        const rect_walk_stack = try gpa.alloc(RectWalkFrame, depth_cap);
        errdefer gpa.free(rect_walk_stack);
        const emit_walk_stack = try gpa.alloc(EmitWalkFrame, depth_cap);
        errdefer gpa.free(emit_walk_stack);
        const slot_boxes = try gpa.alloc(SlotBox, cap);
        errdefer gpa.free(slot_boxes);
        const empty_float_boxes = try gpa.alloc(EmptyFloatBox, roots_cap);

        return .{
            .store = store,
            .nodes = nodes,
            .extras = extras,
            .floats = floats,
            .node_rects = node_rects,
            .node_short_ids = node_short_ids,
            .slot_stack = slot_stack,
            .float_children = float_children,
            .open_stack = open_stack,
            .roots = roots,
            .rect_walk_stack = rect_walk_stack,
            .emit_walk_stack = emit_walk_stack,
            .slot_boxes = slot_boxes,
            .empty_float_boxes = empty_float_boxes,
            .capacity = cap,
            .depth_max = depth_max,
        };
    }

    pub fn deinit(self: *LeviFrame, gpa: std.mem.Allocator) void {
        gpa.free(self.empty_float_boxes);
        gpa.free(self.slot_boxes);
        gpa.free(self.emit_walk_stack);
        gpa.free(self.rect_walk_stack);
        gpa.free(self.roots);
        gpa.free(self.open_stack);
        gpa.free(self.float_children);
        gpa.free(self.slot_stack);
        gpa.free(self.node_short_ids);
        gpa.free(self.node_rects);
        gpa.free(self.floats);
        gpa.free(self.extras);
        gpa.free(self.nodes);
        self.store.deinit(gpa);
        self.* = undefined;
    }

    pub fn begin_frame(self: *LeviFrame, m: metrics.Metrics, measure_gen: u32) void {
        // command.Command boxes are unrounded layout units (command.zig:645); paint.zig
        // (`pixel_rect`) and cells.zig (`round_edges`) perform cumulative edge snapping.
        const snap_enabled = false;
        const scale_factor: f32 = if (m.density > 0) m.density else 1.0;
        const rem_px: f32 = if (m.unit == .cell) 1.0 else 16.0 * (m.line / 20.0);

        self.viewport = m.size;
        self.env = .{ .scale_factor = scale_factor, .rem_px = rem_px };
        self.snap_enabled = snap_enabled;
        self.measure_gen = measure_gen;
        self.store.begin_frame(self.env, measure_gen);

        self.nodes_len = 1;
        self.extras_len = 0;
        self.floats_len = 0;
        self.slot_stack_len = 0;
        self.float_children_len = 0;
        self.open_depth = 1;
        self.roots_len = 1;
        self.has_error = false;

        self.nodes[ROOT_NODE] = .{
            .id = .none,
            .flags = .{ .kind = .root, .is_row = true },
        };
        self.node_rects[ROOT_NODE] = .{
            .x = 0,
            .y = 0,
            .width = m.size.width,
            .height = m.size.height,
        };
        const root_layout: layout_types.LayoutConfig = .{
            .sizing = .{
                .width = .{
                    .type = .fixed,
                    .size = .{ .min_max = .{ .min = m.size.width, .max = m.size.width } },
                },
                .height = .{
                    .type = .fixed,
                    .size = .{ .min_max = .{ .min = m.size.height, .max = m.size.height } },
                },
            },
            .layout_direction = .left_to_right,
        };
        self.open_stack[0] = .{
            .node_idx = ROOT_NODE,
            .id_path = ROOT_ID_PATH,
            .child_slots_start = 0,
            .layout = root_layout,
            .aspect_ratio = 0,
            .is_row = true,
            .cross_aligned = false,
            .clip_x = false,
            .clip_y = false,
            .definite_w = true,
            .definite_h = true,
            .is_floating = false,
            .z_index = 0,
        };
        self.roots[0] = .{
            .node_idx = ROOT_NODE,
            .z_index = 0,
            .decl_order = 0,
            .is_floating = false,
        };
    }

    pub fn cancel(self: *LeviFrame) void {
        self.open_depth = 0;
        self.nodes_len = 0;
        self.extras_len = 0;
        self.floats_len = 0;
        self.slot_stack_len = 0;
        self.float_children_len = 0;
        self.roots_len = 0;
    }

    pub fn box_of(self: *const LeviFrame, id: Id) ?Rect {
        if (self.box_gen == 0 or id == .none) return null;
        const key: u64 = @backingInt(id);
        if (self.store.lookup_slot(key)) |slot| {
            const s_idx = slot.idx();
            if (s_idx < self.slot_box_hi) {
                const sb = self.slot_boxes[s_idx];
                if (sb.gen == self.box_gen and sb.id == key) return sb.rect;
            }
        }
        for (self.empty_float_boxes[0..self.empty_float_boxes_len]) |eb| {
            if (eb.id == id) return eb.rect;
        }
        return null;
    }

    inline fn slot_box_put(self: *LeviFrame, slot: levi.SlotId, id: Id, rect: Rect) void {
        const s_idx = slot.idx();
        if (s_idx >= self.slot_box_hi) {
            if (s_idx > self.slot_box_hi) {
                @memset(self.slot_boxes[self.slot_box_hi..s_idx], .{});
            }
            self.slot_box_hi = s_idx + 1;
        }
        self.slot_boxes[s_idx] = .{
            .rect = rect,
            .id = @backingInt(id),
            .gen = self.box_gen,
        };
    }

    pub fn element_count(self: *const LeviFrame) u32 {
        return self.last_element_count;
    }

    /// Returns the unrounded Levi size of `node_idx` from the just-completed frame (`view.zig`).
    pub fn unrounded_size_of(self: *const LeviFrame, node_idx: u32) ?Size {
        if (node_idx == NONE or node_idx >= self.nodes_len) return null;
        const slot = self.nodes[node_idx].slot;
        if (slot == .none) return null;
        const raw = self.store.unrounded_size[slot.idx()];
        return .{ .width = raw[0], .height = raw[1] };
    }

    pub fn open(
        self: *LeviFrame,
        ctx: *Context,
        id: Id,
        decl: layout_types.ElementDeclaration,
        data_index: DataIndex,
    ) void {
        // Validate declaration percentages match ymui's [0, 1] contract.
        const bad_w = invalid_percent(decl.layout.sizing.width);
        const bad_h = invalid_percent(decl.layout.sizing.height);
        if (bad_w or bad_h) {
            self.fail(ctx, .percentage_over_1, "Element percent sizing must be in [0, 1]");
        }
        // Detect duplicate element IDs opened directly in the same frame.
        if (ctx.ids.getPtr(id)) |entry| {
            if (entry.layout_id != NONE) {
                self.fail(ctx, .duplicate_id, "Duplicate element id opened in frame");
            }
        }
        if (self.nodes_len >= self.nodes.len or self.open_depth >= self.open_stack.len) {
            self.fail(ctx, .elements_capacity_exceeded, "Levi node capacity exceeded");
            return;
        }

        const parent_frame = &self.open_stack[self.open_depth - 1];
        const parent_idx = parent_frame.node_idx;
        const is_floating = decl.floating.attach_to != .none;

        if (is_floating and
            (self.roots_len >= self.roots.len or self.floats_len >= self.floats.len))
        {
            self.fail(ctx, .elements_capacity_exceeded, "Levi floating roots capacity exceeded");
            return;
        }

        const has_extra = decl.custom.custom_data != null or
            decl.border.color.a > 0 or
            decl.clip.child_offset.x != 0 or
            decl.clip.child_offset.y != 0;
        var extra_idx: u16 = NONE_U16;
        if (has_extra) {
            if (self.extras_len >= self.extras.len) {
                self.fail(ctx, .elements_capacity_exceeded, "Levi extras capacity exceeded");
                return;
            }
            extra_idx = @intCast(self.extras_len);
            self.extras[self.extras_len] = .{
                .custom_data = decl.custom.custom_data,
                .border = decl.border,
                .clip_offset = .{ decl.clip.child_offset.x, decl.clip.child_offset.y },
                .child_gap = decl.layout.child_gap,
            };
            self.extras_len += 1;
        }

        var float_idx: u16 = NONE_U16;
        if (is_floating) {
            float_idx = @intCast(self.floats_len);
            self.floats[self.floats_len] = .{
                .layout = decl.layout,
                .floating = decl.floating,
                .aspect_ratio = decl.aspect_ratio.aspect_ratio,
            };
            self.floats_len += 1;
        }

        const node_idx = self.nodes_len;
        self.nodes_len += 1;

        const is_row = decl.layout.layout_direction == .left_to_right;
        const sq_bottom = decl.corner_radius.top_left > decl.corner_radius.bottom_left;
        self.nodes[node_idx] = .{
            .id = id,
            .data_index = data_index,
            .parent_node = parent_idx,
            .bg_rgba = if (decl.background_color.a > 0)
                rgba_from_layout(decl.background_color)
            else
                .{},
            .overlay_rgba = if (decl.overlay_color.a > 0)
                rgba_from_layout(decl.overlay_color)
            else
                .{},
            .radius_tl = decl.corner_radius.top_left,
            .extra_idx = extra_idx,
            .float_idx = float_idx,
            .flags = .{
                .kind = .container,
                .has_image = decl.image.image_data != null,
                .clip_x = decl.clip.horizontal,
                .clip_y = decl.clip.vertical,
                .is_floating_root = is_floating,
                .is_row = is_row,
                .square_bottom = sq_bottom,
            },
        };
        self.node_short_ids[node_idx] = if (id != .none) id.short_id() else 0;
        if (ctx.ids.getPtr(id)) |entry| {
            entry.layout_id = node_idx;
        }

        if (is_floating) {
            self.roots[self.roots_len] = .{
                .node_idx = node_idx,
                .z_index = decl.floating.z_index,
                .decl_order = self.roots_len,
                .is_floating = true,
            };
            self.roots_len += 1;
        } else {
            self.append_child(parent_idx, node_idx);
        }

        const cross_aligned = if (is_row)
            decl.layout.child_alignment.y != .top
        else
            decl.layout.child_alignment.x != .left;

        const w_type = decl.layout.sizing.width.type;
        const h_type = decl.layout.sizing.height.type;
        const parent_def_w = if (is_floating) true else parent_frame.definite_w;
        const parent_def_h = if (is_floating) true else parent_frame.definite_h;
        const definite_w = w_type == .fixed or
            (parent_def_w and (w_type == .grow or w_type == .percent));
        const id_path = node_id_path(id, parent_frame.id_path, self.nodes[parent_idx].child_count);
        const definite_h = h_type == .fixed or
            (parent_def_h and (h_type == .grow or h_type == .percent));

        self.open_stack[self.open_depth] = .{
            .node_idx = node_idx,
            .id_path = id_path,
            .child_slots_start = self.slot_stack_len,
            .layout = decl.layout,
            .aspect_ratio = decl.aspect_ratio.aspect_ratio,
            .is_row = is_row,
            .cross_aligned = cross_aligned,
            .clip_x = decl.clip.horizontal,
            .clip_y = decl.clip.vertical,
            .definite_w = definite_w,
            .definite_h = definite_h,
            .is_floating = is_floating,
            .z_index = if (is_floating) decl.floating.z_index else parent_frame.z_index,
        };
        self.open_depth += 1;
    }

    pub fn close(self: *LeviFrame, ctx: *Context) void {
        if (self.open_depth <= 1) {
            if (!self.has_error) {
                self.fail(ctx, .unbalanced_open_close, "Unbalanced close");
            }
            return;
        }
        self.open_depth -= 1;
        const frame = self.open_stack[self.open_depth];
        const node = &self.nodes[frame.node_idx];
        const child_slots = self.slot_stack[frame.child_slots_start..self.slot_stack_len];

        if (frame.is_floating) {
            // Defer slot acquisition until solve() when the anchor's resolved box is known.
            const count: u32 = @intCast(child_slots.len);
            if (self.float_children_len + count > self.float_children.len) {
                self.fail(
                    ctx,
                    .elements_capacity_exceeded,
                    "Levi float children capacity exceeded",
                );
                self.slot_stack_len = frame.child_slots_start;
                return;
            }
            if (count > 0) {
                const dst = self.float_children[self.float_children_len..][0..count];
                @memcpy(dst, child_slots);
            }
            const f = &self.floats[node.float_idx];
            f.children_start = self.float_children_len;
            f.children_len = count;
            self.float_children_len += count;
            self.slot_stack_len = frame.child_slots_start;
            return;
        }

        const parent_frame = &self.open_stack[self.open_depth - 1];
        const def_main = if (parent_frame.is_row)
            parent_frame.definite_w
        else
            parent_frame.definite_h;
        const parent_info: ParentInfo = .{
            .is_row = parent_frame.is_row,
            .cross_aligned = parent_frame.cross_aligned,
            .clips_main = (parent_frame.is_row and parent_frame.clip_x) or
                (!parent_frame.is_row and parent_frame.clip_y),
            .definite_main = def_main,
        };
        const style = lower_container_style(
            frame.layout,
            frame.clip_x,
            frame.clip_y,
            frame.aspect_ratio,
            parent_info,
            null,
        );
        const slot = self.store.acquire_node(frame.id_path, style, child_slots) catch {
            self.fail(ctx, .hash_map_capacity_exceeded, "Levi LayoutStore capacity exceeded");
            self.slot_stack_len = frame.child_slots_start;
            return;
        };
        node.slot = slot;
        self.slot_stack_len = frame.child_slots_start;

        if (self.slot_stack_len >= self.slot_stack.len) {
            self.fail(ctx, .elements_capacity_exceeded, "Levi slot stack capacity exceeded");
            return;
        }
        self.slot_stack[self.slot_stack_len] = slot;
        self.slot_stack_len += 1;
    }

    pub fn text_element(
        self: *LeviFrame,
        ctx: *Context,
        id: Id,
        span: Span,
        config: layout_types.TextElementConfig,
        data_index: DataIndex,
    ) void {
        if (self.nodes_len >= self.nodes.len or self.slot_stack_len >= self.slot_stack.len) {
            self.fail(ctx, .elements_capacity_exceeded, "Levi text node capacity exceeded");
            return;
        }
        const parent_frame = &self.open_stack[self.open_depth - 1];
        const parent_idx = parent_frame.node_idx;
        const node_idx = self.nodes_len;
        self.nodes_len += 1;

        self.nodes[node_idx] = .{
            .id = id,
            .data_index = data_index,
            .parent_node = parent_idx,
            .text_span = span,
            .flags = .{
                .kind = .text,
                .text_wrap = @intCast(@backingInt(config.wrap_mode)),
                .text_align = @intCast(@backingInt(config.text_alignment)),
            },
        };
        self.node_short_ids[node_idx] = if (id != .none) id.short_id() else 0;

        if (ctx.ids.getPtr(id)) |entry| {
            entry.layout_id = node_idx;
        }
        self.append_child(parent_idx, node_idx);

        const data = ctx.data.items[@backingInt(data_index)];
        const bytes = ctx.text.items[span.start .. span.start + span.len];
        const is_icon = data.icon != .none and ctx.metrics.unit == .pixel;
        const id_path = node_id_path(id, parent_frame.id_path, self.nodes[parent_idx].child_count);

        var style: levi.Style = .{
            .display = .flex,
            .width = .auto,
            .height = .auto,
            .min_width = .{ .px = 0 },
            .min_height = .{ .px = 0 },
            .flex_grow = 0,
            .flex_shrink = 0,
            .flex_basis = .auto,
        };
        var measure_key: levi.MeasureKey = .{};
        const scale = self.env.scale_factor;
        const l1_on = self.store.l1_cache_enabled;

        if (is_icon) {
            const side = data.icon_size.pixels(data.icon) * ctx.metrics.line / 20;
            style.width = .{ .px = side };
            style.height = .{ .px = side };
        } else if (bytes.len == 0) {
            const lh = if (ctx.measure) |m|
                m.label(.{ .role = data.role, .style = data.type_style }, "").height
            else
                0;
            style.width = .{ .px = 0 };
            style.height = .{ .px = lh };
        } else if (config.wrap_mode == .none) {
            const content_hash = std.hash.Wyhash.hash(@as(u64, bytes.len), bytes);
            const font_key = pack_font_key(data, config.wrap_mode, config.text_alignment) |
                PRE_MEASURE_FLAG;
            const mkey = make_pre_measure_key(id_path, content_hash, font_key, scale);
            const sz: Size = if (l1_on)
                if (self.store.measure_cache.lookup(mkey)) |hit|
                    .{ .width = hit.width, .height = hit.height }
                else blk: {
                    var measured: Size = if (ctx.measure) |m|
                        m.label(.{ .role = data.role, .style = data.type_style }, bytes)
                    else
                        .{ .width = 0, .height = 0 };
                    if (ctx.metrics.density > 0 and data.text_width == .label) {
                        measured.width = ctx.metrics.text_width(measured.width);
                    }
                    self.store.measure_cache.insert(mkey, .{
                        .width = measured.width,
                        .height = measured.height,
                        .min_content_width = measured.width,
                        .max_content_width = measured.width,
                    });
                    break :blk measured;
                }
            else blk: {
                var measured: Size = if (ctx.measure) |m|
                    m.label(.{ .role = data.role, .style = data.type_style }, bytes)
                else
                    .{ .width = 0, .height = 0 };
                if (ctx.metrics.density > 0 and data.text_width == .label) {
                    measured.width = ctx.metrics.text_width(measured.width);
                }
                break :blk measured;
            };
            style.width = .{ .px = sz.width };
            style.height = .{ .px = sz.height };
        } else if (config.wrap_mode == .newlines) {
            const content_hash = std.hash.Wyhash.hash(@as(u64, bytes.len), bytes);
            const font_key = pack_font_key(data, config.wrap_mode, config.text_alignment) |
                PRE_MEASURE_FLAG;
            const mkey = make_pre_measure_key(id_path, content_hash, font_key, scale);
            if (l1_on) {
                if (self.store.measure_cache.lookup(mkey)) |hit| {
                    style.width = .{ .px = hit.width };
                    style.height = .{ .px = hit.height };
                } else if (ctx.measure) |m| {
                    const sz = measure_newlines_size(ctx, m, data, bytes);
                    self.store.measure_cache.insert(mkey, .{
                        .width = sz.width,
                        .height = sz.height,
                        .min_content_width = sz.width,
                        .max_content_width = sz.width,
                    });
                    style.width = .{ .px = sz.width };
                    style.height = .{ .px = sz.height };
                } else {
                    style.width = .{ .px = 0 };
                    style.height = .{ .px = 0 };
                }
            } else if (ctx.measure) |m| {
                const sz = measure_newlines_size(ctx, m, data, bytes);
                style.width = .{ .px = sz.width };
                style.height = .{ .px = sz.height };
            } else {
                style.width = .{ .px = 0 };
                style.height = .{ .px = 0 };
            }
        } else {
            const can_shrink = config.wrap_mode == .words and
                parent_frame.is_row and !parent_frame.clip_x;
            style.flex_shrink = if (can_shrink) 1 else 0;

            const has_nl = std.mem.findScalar(u8, bytes, '\n') != null;
            const has_sp = std.mem.findScalar(u8, bytes, ' ') != null;
            const content_hash = std.hash.Wyhash.hash(@as(u64, bytes.len), bytes);
            const base_font_key = pack_font_key(data, config.wrap_mode, config.text_alignment);

            if (!has_nl and !has_sp) {
                const mkey = make_pre_measure_key(
                    id_path,
                    content_hash,
                    base_font_key | PRE_MEASURE_FLAG,
                    scale,
                );
                const sz: Size = if (l1_on)
                    if (self.store.measure_cache.lookup(mkey)) |hit|
                        .{ .width = hit.width, .height = hit.height }
                    else blk: {
                        const kind: metrics.LabelType = .{
                            .role = data.role,
                            .style = data.type_style,
                        };
                        const measured: Size = if (ctx.measure) |m| m_blk: {
                            const line_h = measure_line_height(m, kind, ctx.metrics);
                            const w = if (m.para_advances(kind, bytes)) |xs|
                                xs_width(xs, 0, bytes.len)
                            else
                                m.label(kind, bytes).width;
                            break :m_blk .{ .width = w, .height = line_h };
                        } else .{ .width = 0, .height = 0 };
                        self.store.measure_cache.insert(mkey, .{
                            .width = measured.width,
                            .height = measured.height,
                            .min_content_width = measured.width,
                            .max_content_width = measured.width,
                        });
                        break :blk measured;
                    }
                else blk: {
                    const kind: metrics.LabelType = .{
                        .role = data.role,
                        .style = data.type_style,
                    };
                    break :blk if (ctx.measure) |m| m_blk: {
                        const line_h = measure_line_height(m, kind, ctx.metrics);
                        const w = if (m.para_advances(kind, bytes)) |xs|
                            xs_width(xs, 0, bytes.len)
                        else
                            m.label(kind, bytes).width;
                        break :m_blk .{ .width = w, .height = line_h };
                    } else .{ .width = 0, .height = 0 };
                };
                style.width = .{ .px = sz.width };
                style.height = .{ .px = sz.height };
                self.nodes[node_idx].text_w = sz.width;
                self.nodes[node_idx].text_line_h = sz.height;
                self.nodes[node_idx].flags.has_fast_text = true;
                const wrap_none: u2 = @intCast(@backingInt(layout_types.TextWrapMode.none));
                self.nodes[node_idx].flags.text_wrap = wrap_none;
            } else {
                if (!has_nl) {
                    const pre_key = make_pre_measure_key(
                        id_path,
                        content_hash,
                        base_font_key | PRE_MEASURE_FLAG,
                        scale,
                    );
                    if (l1_on) {
                        if (self.store.measure_cache.lookup(pre_key)) |hit| {
                            self.nodes[node_idx].text_w = hit.max_content_width;
                            self.nodes[node_idx].text_min_w = hit.min_content_width;
                            self.nodes[node_idx].text_line_h = hit.height;
                            self.nodes[node_idx].text_min_lines = @intFromFloat(hit.first_baseline);
                            self.nodes[node_idx].flags.has_fast_text = true;
                        } else if (ctx.measure) |m| {
                            const kind: metrics.LabelType = .{
                                .role = data.role,
                                .style = data.type_style,
                            };
                            if (m.para_advances(kind, bytes)) |xs| {
                                const fast = compute_fast_para_metrics(ctx, m, kind, bytes, xs);
                                self.nodes[node_idx].text_w = fast.total_w;
                                self.nodes[node_idx].text_min_w = fast.min_w;
                                self.nodes[node_idx].text_line_h = fast.line_h;
                                self.nodes[node_idx].text_min_lines = fast.word_lines;
                                self.nodes[node_idx].flags.has_fast_text = true;
                                self.store.measure_cache.insert(pre_key, .{
                                    .width = fast.total_w,
                                    .height = fast.line_h,
                                    .min_content_width = fast.min_w,
                                    .max_content_width = fast.total_w,
                                    .first_baseline = @floatFromInt(fast.word_lines),
                                });
                            }
                        }
                    } else if (ctx.measure) |m| {
                        const kind: metrics.LabelType = .{
                            .role = data.role,
                            .style = data.type_style,
                        };
                        if (m.para_advances(kind, bytes)) |xs| {
                            const fast = compute_fast_para_metrics(ctx, m, kind, bytes, xs);
                            self.nodes[node_idx].text_w = fast.total_w;
                            self.nodes[node_idx].text_min_w = fast.min_w;
                            self.nodes[node_idx].text_line_h = fast.line_h;
                            self.nodes[node_idx].text_min_lines = fast.word_lines;
                            self.nodes[node_idx].flags.has_fast_text = true;
                        }
                    }
                } else if (ctx.measure) |m| {
                    const kind: metrics.LabelType = .{
                        .role = data.role,
                        .style = data.type_style,
                    };
                    var p_start: usize = 0;
                    while (p_start <= bytes.len) {
                        const p_end = std.mem.findScalarPos(u8, bytes, p_start, '\n') orelse
                            bytes.len;
                        if (p_end > p_start) {
                            _ = m.para_advances(kind, bytes[p_start..p_end]);
                        }
                        if (p_end == bytes.len) break;
                        p_start = p_end + 1;
                    }
                }
                measure_key = .{
                    .id = @backingInt(id),
                    .content_version = content_hash,
                    .font_key = base_font_key,
                };
            }
        }

        const slot = self.store.acquire_leaf(id_path, style, measure_key) catch {
            self.fail(ctx, .hash_map_capacity_exceeded, "Levi LayoutStore leaf capacity exceeded");
            return;
        };
        self.nodes[node_idx].slot = slot;
        self.slot_stack[self.slot_stack_len] = slot;
        self.slot_stack_len += 1;
    }

    /// Inserts a view replay marker leaf inside the currently open row container.
    /// Gives the marker leaf the inner size that the row measured when it was recorded.
    pub fn open_view_marker(
        self: *LeviFrame,
        ctx: *Context,
        marker_id: Id,
        slot_index: u8,
        saved_outer: layout_types.Dimensions,
    ) void {
        if (self.nodes_len >= self.nodes.len or self.slot_stack_len >= self.slot_stack.len) {
            self.fail(ctx, .elements_capacity_exceeded, "Levi view marker capacity exceeded");
            return;
        }
        const parent_frame = &self.open_stack[self.open_depth - 1];
        const parent_idx = parent_frame.node_idx;
        const pad = parent_frame.layout.padding;
        const pad_x: f32 = @floatFromInt(pad.left + pad.right);
        const pad_y: f32 = @floatFromInt(pad.top + pad.bottom);
        const inner_w = @max(0, saved_outer.width - pad_x);
        const inner_h = @max(0, saved_outer.height - pad_y);

        const node_idx = self.nodes_len;
        self.nodes_len += 1;

        self.nodes[node_idx] = .{
            .id = marker_id,
            .parent_node = parent_idx,
            .flags = .{ .kind = .view_marker },
            .view_slot = slot_index,
        };
        self.append_child(parent_idx, node_idx);
        self.node_short_ids[node_idx] = 0;

        const style: levi.Style = .{
            .display = .flex,
            .width = .{ .px = inner_w },
            .height = .{ .px = inner_h },
            .min_width = .{ .px = 0 },
            .min_height = .{ .px = 0 },
            .flex_grow = 0,
            .flex_shrink = 1,
            .flex_basis = .auto,
        };
        const slot = self.store.acquire_leaf(@backingInt(marker_id), style, .{}) catch {
            self.fail(
                ctx,
                .elements_capacity_exceeded,
                "Levi view marker store capacity exceeded",
            );
            return;
        };
        self.nodes[node_idx].slot = slot;
        self.slot_stack[self.slot_stack_len] = slot;
        self.slot_stack_len += 1;
    }

    /// Inserts a pinned Layer 3 subtree replay proxy leaf with exact cached geometry.
    pub fn open_subtree_marker(
        self: *LeviFrame,
        ctx: *Context,
        marker_id: Id,
        replay_idx: u16,
        width: f32,
        height: f32,
        margin: ?[4]f32,
    ) u32 {
        if (self.nodes_len >= self.nodes.len or self.slot_stack_len >= self.slot_stack.len) {
            self.fail(ctx, .elements_capacity_exceeded, "Levi subtree marker capacity exceeded");
            return NONE;
        }
        const parent_frame = &self.open_stack[self.open_depth - 1];
        const parent_idx = parent_frame.node_idx;
        const node_idx = self.nodes_len;
        self.nodes_len += 1;

        self.nodes[node_idx] = .{
            .id = marker_id,
            .parent_node = parent_idx,
            .extra_idx = replay_idx,
            .flags = .{ .kind = .subtree_marker },
        };
        self.append_child(parent_idx, node_idx);
        self.node_short_ids[node_idx] = 0;

        var style: levi.Style = .{
            .display = .flex,
            .width = .{ .px = width },
            .height = .{ .px = height },
            .min_width = .{ .px = width },
            .max_width = .{ .px = width },
            .min_height = .{ .px = height },
            .max_height = .{ .px = height },
            .flex_grow = 0,
            .flex_shrink = 0,
            .flex_basis = if (parent_frame.is_row) .{ .px = width } else .{ .px = height },
            .align_self = .flex_start,
            .justify_self = .flex_start,
        };
        if (margin) |m| {
            style.margin = .{
                .left = .{ .px = m[0] },
                .top = .{ .px = m[1] },
                .right = .{ .px = m[2] },
                .bottom = .{ .px = m[3] },
            };
        }
        const id_path = node_id_path(
            marker_id,
            parent_frame.id_path,
            self.nodes[parent_idx].child_count,
        );
        const slot = self.store.acquire_leaf(id_path, style, .{}) catch {
            self.fail(
                ctx,
                .elements_capacity_exceeded,
                "Levi subtree marker store capacity exceeded",
            );
            return NONE;
        };
        self.nodes[node_idx].slot = slot;
        self.slot_stack[self.slot_stack_len] = slot;
        self.slot_stack_len += 1;
        return node_idx;
    }

    pub inline fn current_open_node(self: *const LeviFrame) u32 {
        return self.open_stack[self.open_depth - 1].node_idx;
    }

    pub inline fn node_parent(self: *const LeviFrame, node_idx: u32) u32 {
        return self.nodes[node_idx].parent_node;
    }

    pub inline fn node_rect(self: *const LeviFrame, node_idx: u32) Rect {
        return self.node_rects[node_idx];
    }

    pub inline fn mark_record_hook(self: *LeviFrame, node_idx: u32) void {
        self.nodes[node_idx].flags.has_rec_hook = true;
    }

    /// Runs Levi's iterative solver on the main tree and all floating roots, populates final
    /// screen-space boxes (with `clip.child_offset` applied), and sweeps unused slots.
    pub fn solve(self: *LeviFrame, ctx: *Context) void {
        defer self.store.end_frame();
        if (self.has_error) return;
        assert(self.open_depth == 1);

        var bridge: MeasureBridge = .{ .frame = self, .ctx = ctx };
        const measure_ctx: levi.MeasureCtx = .{
            .ptr = &bridge,
            .measure_fn = measure_callback,
        };

        // 1. Acquire and solve the implicit viewport root and its non-floating tree.
        const root_children = self.slot_stack[0..self.slot_stack_len];
        const root_style: levi.Style = .{
            .display = .flex,
            .direction = .row,
            .width = .{ .px = self.viewport.width },
            .height = .{ .px = self.viewport.height },
            .align_items = .flex_start,
            .justify_content = .flex_start,
        };
        const root_slot = self.store.acquire_node(ROOT_ID_PATH, root_style, root_children) catch {
            self.fail(ctx, .elements_capacity_exceeded, "Levi root capacity exceeded");
            return;
        };
        self.nodes[ROOT_NODE].slot = root_slot;

        const solve_res = if (self.snap_enabled)
            self.store.solve(
                root_slot,
                self.viewport.width,
                self.viewport.height,
                self.env,
                measure_ctx,
            )
        else
            self.store.solve_unrounded(
                root_slot,
                self.viewport.width,
                self.viewport.height,
                self.env,
                measure_ctx,
            );
        _ = solve_res catch {
            self.fail(ctx, .arena_capacity_exceeded, "Levi solver capacity exceeded");
            return;
        };

        // 2. Populate final screen rects for the main tree (applying clip.child_offset).
        self.box_gen +%= 1;
        if (self.box_gen == 0) {
            self.slot_box_hi = 0;
            self.box_gen = 1;
        }
        self.empty_float_boxes_len = 0;
        self.resolve_subtree_rects(ROOT_NODE, 0, 0);

        // 3. Solve and place each floating root in declaration order.
        for (self.roots[1..self.roots_len]) |root_entry| {
            const node = &self.nodes[root_entry.node_idx];
            const f = self.floats[node.float_idx];
            const anchor_rect = self.resolve_anchor_rect(ctx, node.*, f.floating) orelse return;
            const attach_to_anchor = f.floating.attach_to != .root;
            const anchor_size: Size = if (attach_to_anchor) .{
                .width = anchor_rect.width + f.floating.expand.width,
                .height = anchor_rect.height + f.floating.expand.height,
            } else .{
                .width = self.viewport.width + f.floating.expand.width,
                .height = self.viewport.height + f.floating.expand.height,
            };

            if (f.children_len == 0 and f.aspect_ratio <= 0 and !self.snap_enabled) {
                // Fast path for empty floating overlays (scrollbars, rails, hit plates).
                const pad = f.layout.padding;
                const fw = resolve_empty_floating_axis(
                    f.layout.sizing.width,
                    anchor_size.width,
                    @floatFromInt(pad.left + pad.right),
                );
                const fh = resolve_empty_floating_axis(
                    f.layout.sizing.height,
                    anchor_size.height,
                    @floatFromInt(pad.top + pad.bottom),
                );
                const parent_pt = attach_point_offset(
                    f.floating.attach_points.parent,
                    anchor_rect.width,
                    anchor_rect.height,
                );
                const elem_pt = attach_point_offset(
                    f.floating.attach_points.element,
                    fw,
                    fh,
                );
                const rect: Rect = .{
                    .x = anchor_rect.x + parent_pt[0] - elem_pt[0] +
                        f.floating.offset.x - f.floating.expand.width * 0.5,
                    .y = anchor_rect.y + parent_pt[1] - elem_pt[1] +
                        f.floating.offset.y - f.floating.expand.height * 0.5,
                    .width = fw,
                    .height = fh,
                };
                self.node_rects[root_entry.node_idx] = rect;
                if (node.id != .none and
                    self.empty_float_boxes_len < self.empty_float_boxes.len)
                {
                    self.empty_float_boxes[self.empty_float_boxes_len] = .{
                        .id = node.id,
                        .rect = rect,
                    };
                    self.empty_float_boxes_len += 1;
                }
                continue;
            }

            const style = lower_container_style(
                f.layout,
                node.flags.clip_x,
                node.flags.clip_y,
                f.aspect_ratio,
                null,
                anchor_size,
            );
            const fchildren = self.float_children[f.children_start..][0..f.children_len];
            const slot = self.store.acquire_node(@backingInt(node.id), style, fchildren) catch {
                self.fail(ctx, .elements_capacity_exceeded, "Levi floating slot capacity exceeded");
                return;
            };
            node.slot = slot;

            const fsolve_res = if (self.snap_enabled)
                self.store.solve(
                    slot,
                    self.viewport.width,
                    self.viewport.height,
                    self.env,
                    measure_ctx,
                )
            else
                self.store.solve_unrounded(
                    slot,
                    self.viewport.width,
                    self.viewport.height,
                    self.env,
                    measure_ctx,
                );
            _ = fsolve_res catch {
                self.fail(ctx, .arena_capacity_exceeded, "Levi floating solver capacity exceeded");
                return;
            };

            const fsize: [2]f32 = if (self.snap_enabled) blk: {
                const sb = self.store.box(slot);
                break :blk .{ sb.width, sb.height };
            } else self.store.unrounded_size[slot.idx()];
            const parent_pt = attach_point_offset(
                f.floating.attach_points.parent,
                anchor_rect.width,
                anchor_rect.height,
            );
            const elem_pt = attach_point_offset(
                f.floating.attach_points.element,
                fsize[0],
                fsize[1],
            );
            const raw_ox = anchor_rect.x + parent_pt[0] - elem_pt[0] +
                f.floating.offset.x - f.floating.expand.width * 0.5;
            const raw_oy = anchor_rect.y + parent_pt[1] - elem_pt[1] +
                f.floating.offset.y - f.floating.expand.height * 0.5;
            const origin_x = if (self.snap_enabled)
                levi.round_dp(raw_ox, self.env.scale_factor) / self.env.scale_factor
            else
                raw_ox;
            const origin_y = if (self.snap_enabled)
                levi.round_dp(raw_oy, self.env.scale_factor) / self.env.scale_factor
            else
                raw_oy;

            self.resolve_subtree_rects(root_entry.node_idx, origin_x, origin_y);
        }

        self.last_element_count = if (self.nodes_len > 0) self.nodes_len - 1 else 0;
    }

    /// Emits the complete render-command stream directly into `ctx.commands` in z-layer order.
    pub fn emit_commands(
        self: *LeviFrame,
        ctx: *Context,
        hints: *command.ScrollHints,
    ) context.Error!void {
        var viewports = collect_scroll_viewports(ctx);

        // Stable insertion sort of roots by (z_index, decl_order).
        // `roots` is small (typically 1..16) and nearly sorted.
        const roots = self.roots[0..self.roots_len];
        for (1..roots.len) |i| {
            const key = roots[i];
            var j = i;
            while (j > 0 and (roots[j - 1].z_index > key.z_index or
                (roots[j - 1].z_index == key.z_index and
                    roots[j - 1].decl_order > key.decl_order)))
            {
                roots[j] = roots[j - 1];
                j -= 1;
            }
            roots[j] = key;
        }

        const base_clip: Rect = if (self.viewport.width > 0 and self.viewport.height > 0)
            .{ .x = 0, .y = 0, .width = self.viewport.width, .height = self.viewport.height }
        else
            .{ .x = -1e9, .y = -1e9, .width = 2e9, .height = 2e9 };

        for (roots) |root_entry| {
            var root_clipped = false;
            const root_clip = base_clip;
            if (root_entry.is_floating) {
                const node = self.nodes[root_entry.node_idx];
                const flt = self.floats[node.float_idx].floating;
                if (flt.clip_to == .attached_parent) {
                    if (self.floating_clip_rect(node, flt)) |clip| {
                        try append_cmd(ctx, .{
                            .box = clip.box,
                            .z = root_entry.z_index,
                            .data = .none,
                            .kind = .{ .scissor_start = .{
                                .horizontal = clip.horizontal,
                                .vertical = clip.vertical,
                            } },
                        });
                        root_clipped = true;
                    }
                }
            }

            try self.emit_subtree(
                ctx,
                root_entry.node_idx,
                root_entry.z_index,
                root_clip,
                &viewports,
                hints,
            );

            if (root_clipped) {
                try append_cmd(ctx, .{
                    .box = .{},
                    .z = 0,
                    .data = .none,
                    .kind = .scissor_end,
                });
            }
        }
    }

    fn emit_subtree(
        self: *const LeviFrame,
        ctx: *Context,
        root_idx: u32,
        z: i16,
        root_clip: Rect,
        viewports: *ScrollViewportState,
        hints: *command.ScrollHints,
    ) context.Error!void {
        var sp: usize = 0;
        self.emit_walk_stack[0] = .{
            .node_idx = root_idx,
            .next_child = self.nodes[root_idx].first_child,
            .entered = false,
            .emitted_overlay = false,
            .emitted_scissor = false,
            .clip_rect = root_clip,
        };
        sp = 1;

        while (sp > 0) {
            const frame = &self.emit_walk_stack[sp - 1];
            const node = &self.nodes[frame.node_idx];

            if (!frame.entered) {
                frame.entered = true;
                if (node.flags.has_rec_hook) {
                    ctx.subtrees.on_emit_enter(
                        frame.node_idx,
                        @intCast(ctx.commands.items.len),
                        frame.clip_rect,
                    );
                }
                switch (node.kind()) {
                    .root => {},
                    .view_marker => {
                        _ = try view.draw_marker_slot(ctx, node.view_slot);
                        if (node.flags.has_rec_hook) {
                            ctx.subtrees.on_emit_exit(
                                frame.node_idx,
                                @intCast(ctx.commands.items.len),
                            );
                        }
                        sp -= 1;
                        continue;
                    },
                    .subtree_marker => {
                        if (node.extra_idx != NONE_U16) {
                            try ctx.subtrees.emit_replay(ctx, node.extra_idx, frame.clip_rect);
                        }
                        if (node.flags.has_rec_hook) {
                            ctx.subtrees.on_emit_exit(
                                frame.node_idx,
                                @intCast(ctx.commands.items.len),
                            );
                        }
                        sp -= 1;
                        continue;
                    },
                    .text => {
                        try self.emit_text(ctx, frame.node_idx, z, frame.clip_rect);
                        if (node.flags.has_rec_hook) {
                            ctx.subtrees.on_emit_exit(
                                frame.node_idx,
                                @intCast(ctx.commands.items.len),
                            );
                        }
                        sp -= 1;
                        continue;
                    },
                    .container => {
                        const box = self.node_rects[frame.node_idx];
                        const data_index = node.data_index;
                        const data: UserData = if (data_index == .none)
                            .{}
                        else
                            ctx.data.items[@backingInt(data_index)];

                        if (node.overlay_rgba.a > 0) {
                            try append_cmd(ctx, .{
                                .box = box,
                                .z = z,
                                .data = data_index,
                                .kind = .{ .overlay_start = .{ .color = node.overlay_rgba } },
                            });
                            frame.emitted_overlay = true;
                        }

                        if (node.flags.clip_x or node.flags.clip_y) {
                            try append_cmd(ctx, .{
                                .box = box,
                                .z = z,
                                .data = data_index,
                                .kind = .{ .scissor_start = .{
                                    .horizontal = node.flags.clip_x,
                                    .vertical = node.flags.clip_y,
                                } },
                            });
                            frame.emitted_scissor = true;
                            note_scroll_hint(viewports, hints, box);
                        }

                        const custom_data = if (node.extra_idx != NONE_U16)
                            self.extras[node.extra_idx].custom_data
                        else
                            null;
                        const visible = rects_overlap(box, frame.clip_rect);
                        if (custom_data != null) {
                            if (try Canvas.draw_marker_box(ctx, custom_data, box, z)) {
                                // Canvas leaf: recorded ops already expanded.
                            } else if (visible) {
                                const custom_kind: Command.Kind = .{
                                    .custom = if (data.composer_hill) |hill|
                                        .{ .composer_hill = hill }
                                    else
                                        .{ .color = node.bg_rgba },
                                };
                                try append_cmd(ctx, .{
                                    .box = box,
                                    .z = z,
                                    .data = data_index,
                                    .kind = custom_kind,
                                });
                            }
                        } else if (node.flags.has_image) {
                            if (visible) {
                                var img_box = box;
                                const payload = resolve_image_data(ctx, data_index, &img_box);
                                try append_cmd(ctx, .{
                                    .box = img_box,
                                    .z = z,
                                    .data = data_index,
                                    .kind = .{ .image = payload },
                                });
                            }
                        } else if (node.bg_rgba.a > 0 and visible) {
                            var fill_box = box;
                            if (data.snap_fill_origin) {
                                fill_box.x = @round(fill_box.x);
                                fill_box.y = @round(fill_box.y);
                            }
                            const inset = @min(data.paint_inset_y, fill_box.height / 2);
                            fill_box.y += inset;
                            fill_box.height -= 2 * inset;

                            const radius = node.radius_tl;
                            if (ctx.shadows and data.popup_shadow) {
                                const scale = ctx.metrics.line / 20;
                                const toast = z == layer_file.Layer.toast.z() and
                                    ctx.metrics.unit == .pixel;
                                const offset_y: f32 = if (toast) 2 else 6;
                                const off_y: f32 = if (ctx.metrics.unit == .cell)
                                    1
                                else
                                    offset_y * scale;
                                try append_cmd(ctx, .{
                                    .box = fill_box,
                                    .z = z,
                                    .data = data_index,
                                    .kind = .{ .custom = .{ .popup_shadow = .{
                                        .color = .{ .a = if (toast) 64 else 110 },
                                        .radius = radius,
                                        .blur = @as(f32, if (toast) 4 else 12) * scale,
                                        .offset_y = off_y,
                                    } } },
                                });
                            }

                            var fill = data.fill_override orelse
                                ctx.options.theme.rgba(data.color);
                            fill.a = @min(fill.a, data.fill_alpha_max);
                            const join_r = if (data.join == .none)
                                0
                            else
                                ctx.metrics.radius(.inner);
                            const flush_l = if (data.join == .flush_left)
                                ctx.metrics.radius(.card)
                            else
                                0;
                            try append_cmd(ctx, .{
                                .box = fill_box,
                                .z = z,
                                .data = data_index,
                                .kind = .{ .rectangle = .{
                                    .color = fill,
                                    .radius = radius,
                                    .square_bottom = node.flags.square_bottom,
                                    .join_radius = join_r,
                                    .flush_left = flush_l,
                                } },
                            });
                        }
                    },
                }
            }

            // Descend into next child if any.
            if (frame.next_child != NONE) {
                const child_idx = frame.next_child;
                frame.next_child = self.nodes[child_idx].next_sibling;
                assert(sp < self.emit_walk_stack.len);
                self.emit_walk_stack[sp] = .{
                    .node_idx = child_idx,
                    .next_child = self.nodes[child_idx].first_child,
                    .entered = false,
                    .emitted_overlay = false,
                    .emitted_scissor = false,
                    .clip_rect = frame.clip_rect,
                };
                sp += 1;
                continue;
            }

            // Leaving container: between_children borders, outer border, scissor_end, overlay_end.
            if (node.kind() == .container) {
                if (node.extra_idx != NONE_U16) {
                    const extra = &self.extras[node.extra_idx];
                    if (extra.border.color.a > 0) {
                        const box = self.node_rects[frame.node_idx];
                        const data_index = node.data_index;
                        const data: UserData = if (data_index == .none)
                            .{}
                        else
                            ctx.data.items[@backingInt(data_index)];
                        const bw = extra.border.width;
                        const border_color = data.border_override orelse
                            ctx.options.theme.rgba(data.border_color);

                        if (bw.between_children > 0 and node.child_count >= 2) {
                            const thickness: f32 = @floatFromInt(bw.between_children);
                            const half_gap: f32 = @as(f32, @floatFromInt(extra.child_gap)) * 0.5;
                            const is_row = node.flags.is_row;
                            var c = node.first_child;
                            var first = true;
                            while (c != NONE) : (c = self.nodes[c].next_sibling) {
                                if (first) {
                                    first = false;
                                    continue;
                                }
                                const cbox = self.node_rects[c];
                                const div_box: Rect = if (is_row) .{
                                    .x = cbox.x - half_gap - thickness * 0.5,
                                    .y = box.y + @as(f32, @floatFromInt(bw.top)),
                                    .width = thickness,
                                    .height = @max(
                                        0,
                                        box.height - @as(f32, @floatFromInt(bw.top + bw.bottom)),
                                    ),
                                } else .{
                                    .x = box.x + @as(f32, @floatFromInt(bw.left)),
                                    .y = cbox.y - half_gap - thickness * 0.5,
                                    .width = @max(
                                        0,
                                        box.width - @as(f32, @floatFromInt(bw.left + bw.right)),
                                    ),
                                    .height = thickness,
                                };
                                try append_cmd(ctx, .{
                                    .box = div_box,
                                    .z = z,
                                    .data = data_index,
                                    .kind = .{ .rectangle = .{ .color = border_color } },
                                });
                            }
                        }

                        const has_edge = bw.left > 0 or bw.right > 0 or
                            bw.top > 0 or bw.bottom > 0;
                        if (has_edge and rects_overlap(box, frame.clip_rect)) {
                            var border_box = box;
                            const inset = @min(data.paint_inset_y, border_box.height / 2);
                            border_box.y += inset;
                            border_box.height -= 2 * inset;
                            try append_cmd(ctx, .{
                                .box = border_box,
                                .z = 0,
                                .data = data_index,
                                .kind = .{ .border = .{
                                    .color = border_color,
                                    .width = .{
                                        .left = bw.left,
                                        .right = bw.right,
                                        .top = bw.top,
                                        .bottom = bw.bottom,
                                    },
                                    .radius = node.radius_tl,
                                    .dash = data.border_dash,
                                } },
                            });
                        }
                    }
                }

                if (frame.emitted_scissor) {
                    try append_cmd(ctx, .{
                        .box = .{},
                        .z = 0,
                        .data = .none,
                        .kind = .scissor_end,
                    });
                }
                if (frame.emitted_overlay) {
                    try append_cmd(ctx, .{
                        .box = .{},
                        .z = z,
                        .data = .none,
                        .kind = .overlay_end,
                    });
                }
            }

            if (node.flags.has_rec_hook) {
                ctx.subtrees.on_emit_exit(frame.node_idx, @intCast(ctx.commands.items.len));
            }
            sp -= 1;
        }
    }

    fn emit_text(
        self: *const LeviFrame,
        ctx: *Context,
        node_idx: u32,
        z: i16,
        clip_rect: Rect,
    ) context.Error!void {
        const node = self.nodes[node_idx];
        const data_index = node.data_index;
        const data: UserData = if (data_index == .none)
            .{}
        else
            ctx.data.items[@backingInt(data_index)];
        const span = node.text_span;
        const bytes = ctx.text.items[span.start .. span.start + span.len];
        const is_icon = data.icon != .none and ctx.metrics.unit == .pixel;

        if (bytes.len == 0 and !is_icon) return;

        var color = data.ink_override orelse ctx.options.theme.text_rgba(data.color, data.code);
        color.a = @intCast(@divTrunc(@as(u16, color.a) * data.text_opacity + 127, 255));

        const node_box = self.node_rects[node_idx];
        const unrounded = self.store.unrounded_size[node.slot.idx()];
        const wrap_mode = node.text_wrap();
        const text_align = node.text_align();

        // Fast path: icons, no-wrap labels, and single-word labels never split into multiple lines.
        if (is_icon or wrap_mode == .none) {
            const line_w = if (node.flags.has_fast_text) node.text_w else unrounded[0];
            const line_h = if (node.flags.has_fast_text) node.text_line_h else unrounded[1];
            const line_box: Rect = .{
                .x = node_box.x + align_offset_x(text_align, node_box.width, line_w),
                .y = node_box.y,
                .width = line_w,
                .height = line_h,
            };
            if (rects_overlap(line_box, clip_rect)) {
                try emit_text_line(ctx, data_index, data, span, line_box, z, color);
            }
            return;
        }

        // Fast path: single-paragraph `.words` text that fits on one line.
        const wrap_w = unrounded[0];
        if (wrap_mode == .words and node.flags.has_fast_text and node.text_w <= wrap_w + 0.001) {
            const line_box: Rect = .{
                .x = node_box.x + align_offset_x(text_align, node_box.width, node.text_w),
                .y = node_box.y,
                .width = node.text_w,
                .height = node.text_line_h,
            };
            if (rects_overlap(line_box, clip_rect)) {
                try emit_text_line(ctx, data_index, data, span, line_box, z, color);
            }
            return;
        }

        const measure = ctx.measure.?;
        const kind: metrics.LabelType = .{ .role = data.role, .style = data.type_style };
        const line_h = if (node.flags.has_fast_text)
            node.text_line_h
        else
            measure_line_height(measure, kind, ctx.metrics);

        if (wrap_mode == .newlines) {
            var y: f32 = 0;
            var pos: usize = 0;
            while (pos <= bytes.len) {
                const nl = std.mem.findScalarPos(u8, bytes, pos, '\n') orelse bytes.len;
                const seg = bytes[pos..nl];
                if (seg.len > 0) {
                    const line_w = measure_segment_width(ctx, measure, kind, data, seg, false);
                    const seg_span: Span = .{
                        .start = span.start + @as(u32, @intCast(pos)),
                        .len = @intCast(seg.len),
                    };
                    const line_box: Rect = .{
                        .x = node_box.x + align_offset_x(text_align, node_box.width, line_w),
                        .y = node_box.y + y,
                        .width = line_w,
                        .height = line_h,
                    };
                    if (rects_overlap(line_box, clip_rect)) {
                        try emit_text_line(ctx, data_index, data, seg_span, line_box, z, color);
                    }
                }
                y += line_h;
                if (nl == bytes.len) break;
                pos = nl + 1;
            }
            return;
        }

        // Word-wrapping mode (`.words`). Use unrounded solved width as wrap budget so device-pixel
        // edge snapping never introduces an extra line break that layout did not budget for.
        var y: f32 = 0;
        var para_start: usize = 0;
        while (para_start <= bytes.len) {
            const para_end = std.mem.findScalarPos(u8, bytes, para_start, '\n') orelse bytes.len;
            const para = bytes[para_start..para_end];
            if (para.len == 0) {
                y += line_h;
            } else {
                var iter = WordWrapIter.init(ctx, measure, kind, data, para, wrap_w);
                while (iter.next()) |line| {
                    if (line.len > 0) {
                        const seg_span: Span = .{
                            .start = span.start + @as(u32, @intCast(para_start + line.start)),
                            .len = @intCast(line.len),
                        };
                        const line_box: Rect = .{
                            .x = node_box.x +
                                align_offset_x(text_align, node_box.width, line.width),
                            .y = node_box.y + y,
                            .width = line.width,
                            .height = line_h,
                        };
                        if (rects_overlap(line_box, clip_rect)) {
                            try emit_text_line(
                                ctx,
                                data_index,
                                data,
                                seg_span,
                                line_box,
                                z,
                                color,
                            );
                        }
                    }
                    y += line_h;
                }
            }
            if (para_end == bytes.len) break;
            para_start = para_end + 1;
        }
    }

    fn resolve_subtree_rects(self: *LeviFrame, root_idx: u32, base_x: f32, base_y: f32) void {
        const snapped = self.snap_enabled;
        self.rect_walk_stack[0] = .{
            .node_idx = root_idx,
            .next_child = self.nodes[root_idx].first_child,
            .origin_x = base_x,
            .origin_y = base_y,
        };
        var sp: usize = 1;

        // Compute root rect first.
        if (root_idx != ROOT_NODE) {
            const rnode = &self.nodes[root_idx];
            const rect: Rect = if (snapped) blk: {
                const b = self.store.box(rnode.slot);
                break :blk .{
                    .x = base_x + b.x,
                    .y = base_y + b.y,
                    .width = b.width,
                    .height = b.height,
                };
            } else blk: {
                const pos = self.store.unrounded_pos[rnode.slot.idx()];
                const sz = self.store.unrounded_size[rnode.slot.idx()];
                break :blk .{
                    .x = base_x + pos[0],
                    .y = base_y + pos[1],
                    .width = sz[0],
                    .height = sz[1],
                };
            };
            self.node_rects[root_idx] = rect;
            if (rnode.id != .none and rnode.kind() != .view_marker and
                rnode.kind() != .subtree_marker)
            {
                self.slot_box_put(rnode.slot, rnode.id, rect);
            }
            if (!snapped) {
                self.rect_walk_stack[0].origin_x = rect.x;
                self.rect_walk_stack[0].origin_y = rect.y;
            }
            if ((rnode.flags.clip_x or rnode.flags.clip_y) and rnode.extra_idx != NONE_U16) {
                const off = self.extras[rnode.extra_idx].clip_offset;
                self.rect_walk_stack[0].origin_x += off[0];
                self.rect_walk_stack[0].origin_y += off[1];
            }
        }

        while (sp > 0) {
            const top = &self.rect_walk_stack[sp - 1];
            if (top.next_child == NONE) {
                sp -= 1;
                continue;
            }
            const child_idx = top.next_child;
            const cnode = &self.nodes[child_idx];
            top.next_child = cnode.next_sibling;

            const rect: Rect = if (snapped) blk: {
                const b = self.store.box(cnode.slot);
                break :blk .{
                    .x = top.origin_x + b.x,
                    .y = top.origin_y + b.y,
                    .width = b.width,
                    .height = b.height,
                };
            } else blk: {
                const pos = self.store.unrounded_pos[cnode.slot.idx()];
                const sz = self.store.unrounded_size[cnode.slot.idx()];
                break :blk .{
                    .x = top.origin_x + pos[0],
                    .y = top.origin_y + pos[1],
                    .width = sz[0],
                    .height = sz[1],
                };
            };
            self.node_rects[child_idx] = rect;
            if (cnode.id != .none and cnode.kind() != .view_marker and
                cnode.kind() != .subtree_marker)
            {
                self.slot_box_put(cnode.slot, cnode.id, rect);
            }

            if (cnode.first_child != NONE) {
                var child_ox = if (snapped) top.origin_x else rect.x;
                var child_oy = if (snapped) top.origin_y else rect.y;
                if ((cnode.flags.clip_x or cnode.flags.clip_y) and cnode.extra_idx != NONE_U16) {
                    const off = self.extras[cnode.extra_idx].clip_offset;
                    child_ox += off[0];
                    child_oy += off[1];
                }
                assert(sp < self.rect_walk_stack.len);
                self.rect_walk_stack[sp] = .{
                    .node_idx = child_idx,
                    .next_child = cnode.first_child,
                    .origin_x = child_ox,
                    .origin_y = child_oy,
                };
                sp += 1;
            }
        }
    }

    fn resolve_anchor_rect(
        self: *LeviFrame,
        ctx: *Context,
        node: Node,
        flt: layout_types.FloatingElementConfig,
    ) ?Rect {
        return switch (flt.attach_to) {
            .none, .root => .{
                .x = 0,
                .y = 0,
                .width = self.viewport.width,
                .height = self.viewport.height,
            },
            .parent => if (node.parent_node != NONE and node.parent_node != ROOT_NODE)
                self.node_rects[node.parent_node]
            else
                .{
                    .x = 0,
                    .y = 0,
                    .width = self.viewport.width,
                    .height = self.viewport.height,
                },
            .element_with_id => blk: {
                const target_id = flt.parent_id;
                if (target_id != 0 and self.nodes_len > 1) {
                    if (std.mem.indexOfScalar(
                        u32,
                        self.node_short_ids[1..self.nodes_len],
                        target_id,
                    )) |rel| {
                        break :blk self.node_rects[rel + 1];
                    }
                }
                self.fail(
                    ctx,
                    .floating_container_parent_not_found,
                    "Floating attach_to element_with_id not found",
                );
                break :blk null;
            },
        };
    }

    const FloatingClip = struct {
        box: Rect,
        horizontal: bool,
        vertical: bool,
    };

    fn floating_clip_rect(
        self: *const LeviFrame,
        node: Node,
        flt: layout_types.FloatingElementConfig,
    ) ?FloatingClip {
        var cur: u32 = switch (flt.attach_to) {
            .parent => node.parent_node,
            .element_with_id => blk: {
                const target_id = flt.parent_id;
                if (target_id != 0 and self.nodes_len > 1) {
                    if (std.mem.indexOfScalar(
                        u32,
                        self.node_short_ids[1..self.nodes_len],
                        target_id,
                    )) |rel| {
                        break :blk @intCast(rel + 1);
                    }
                }
                break :blk NONE;
            },
            .none, .root => return null,
        };

        var result: ?Rect = null;
        var clip_h = false;
        var clip_v = false;

        var steps: u32 = 0;
        while (cur != NONE and cur != ROOT_NODE and steps <= self.depth_max + 4) : (steps += 1) {
            const anc = self.nodes[cur];
            if (anc.flags.clip_x or anc.flags.clip_y) {
                const abox = self.node_rects[cur];
                if (result) |*vis| {
                    if (anc.flags.clip_x) {
                        const right = @min(vis.x + vis.width, abox.x + abox.width);
                        vis.x = @max(vis.x, abox.x);
                        vis.width = @max(0, right - vis.x);
                    }
                    if (anc.flags.clip_y) {
                        const bottom = @min(vis.y + vis.height, abox.y + abox.height);
                        vis.y = @max(vis.y, abox.y);
                        vis.height = @max(0, bottom - vis.y);
                    }
                } else {
                    result = abox;
                }
                clip_h = clip_h or anc.flags.clip_x;
                clip_v = clip_v or anc.flags.clip_y;
            }
            if (anc.flags.is_floating_root) {
                if (self.floats[anc.float_idx].floating.clip_to != .attached_parent) break;
            }
            cur = anc.parent_node;
        }

        const box = result orelse return null;
        return .{ .box = box, .horizontal = clip_h, .vertical = clip_v };
    }

    fn append_child(self: *LeviFrame, parent_idx: u32, child_idx: u32) void {
        const parent = &self.nodes[parent_idx];
        if (parent.first_child == NONE) {
            parent.first_child = child_idx;
            parent.last_child = child_idx;
        } else {
            self.nodes[parent.last_child].next_sibling = child_idx;
            parent.last_child = child_idx;
        }
        parent.child_count += 1;
    }

    fn fail(
        self: *LeviFrame,
        ctx: *Context,
        kind: layout_types.LayoutError,
        detail: []const u8,
    ) void {
        self.has_error = true;
        ctx.record_layout_error(kind, detail);
    }
};

// --- Style lowering (docs/design/levi.md §2.1) ---

const ParentInfo = struct {
    is_row: bool,
    cross_aligned: bool,
    clips_main: bool = false,
    definite_main: bool = true,
};

fn lower_container_style(
    layout: layout_types.LayoutConfig,
    clip_x: bool,
    clip_y: bool,
    aspect_ratio: f32,
    parent: ?ParentInfo,
    floating_anchor: ?Size,
) levi.Style {
    var s: levi.Style = .{
        .display = .flex,
        .direction = if (layout.layout_direction == .left_to_right) .row else .column,
        .padding = .{
            .left = .{ .px = @floatFromInt(layout.padding.left) },
            .right = .{ .px = @floatFromInt(layout.padding.right) },
            .top = .{ .px = @floatFromInt(layout.padding.top) },
            .bottom = .{ .px = @floatFromInt(layout.padding.bottom) },
        },
        .gap_x = .{ .px = @floatFromInt(layout.child_gap) },
        .gap_y = .{ .px = @floatFromInt(layout.child_gap) },
        .overflow_x = if (clip_x) .hidden else .visible,
        .overflow_y = if (clip_y) .hidden else .visible,
        .aspect_ratio = if (aspect_ratio > 0) aspect_ratio else null,
    };

    const is_row = layout.layout_direction == .left_to_right;
    if (is_row) {
        s.justify_content = switch (layout.child_alignment.x) {
            .left => .flex_start,
            .center => .center,
            .right => .flex_end,
        };
        s.align_items = switch (layout.child_alignment.y) {
            .top => .flex_start,
            .center => .center,
            .bottom => .flex_end,
        };
    } else {
        s.justify_content = switch (layout.child_alignment.y) {
            .top => .flex_start,
            .center => .center,
            .bottom => .flex_end,
        };
        s.align_items = switch (layout.child_alignment.x) {
            .left => .flex_start,
            .center => .center,
            .right => .flex_end,
        };
    }

    if (floating_anchor) |anchor| {
        apply_floating_axis(&s, layout.sizing.width, true, anchor.width);
        apply_floating_axis(&s, layout.sizing.height, false, anchor.height);
        return s;
    }

    const w_is_main = if (parent) |p| p.is_row else true;
    const h_is_main = if (parent) |p| !p.is_row else false;
    const parent_cross_aligned = if (parent) |p| p.cross_aligned else false;
    const parent_clips_main = if (parent) |p| p.clips_main else false;
    const parent_definite_main = if (parent) |p| p.definite_main else true;

    apply_axis(
        &s,
        layout.sizing.width,
        true,
        w_is_main,
        parent != null,
        parent_cross_aligned,
        parent_clips_main,
        parent_definite_main,
    );
    apply_axis(
        &s,
        layout.sizing.height,
        false,
        h_is_main,
        parent != null,
        parent_cross_aligned,
        parent_clips_main,
        parent_definite_main,
    );
    return s;
}

fn apply_axis(
    s: *levi.Style,
    axis: layout_types.SizingAxis,
    is_width: bool,
    is_main: bool,
    has_parent: bool,
    parent_cross_aligned: bool,
    parent_clips_main: bool,
    parent_definite_main: bool,
) void {
    const dim_ptr = if (is_width) &s.width else &s.height;
    const min_ptr = if (is_width) &s.min_width else &s.min_height;
    const max_ptr = if (is_width) &s.max_width else &s.max_height;

    switch (axis.type) {
        .fixed => {
            const v = axis.size.min_max.min;
            dim_ptr.* = .{ .px = v };
            min_ptr.* = .{ .px = v };
            max_ptr.* = .{ .px = v };
            if (is_main) {
                s.flex_grow = 0;
                s.flex_shrink = 0;
            }
        },
        .fit => {
            const b = axis.size.min_max;
            dim_ptr.* = .auto;
            min_ptr.* = if (b.min > 0)
                .{ .px = b.min }
            else if (is_width and is_main and !parent_clips_main)
                .auto
            else
                .{ .px = 0 };
            max_ptr.* = if (b.max > 0) .{ .px = b.max } else .auto;
            if (is_main) {
                s.flex_grow = 0;
                s.flex_shrink = if (parent_clips_main) 0 else 1;
                s.flex_basis = .auto;
            }
        },
        .grow => {
            const b = axis.size.min_max;
            min_ptr.* = .{ .px = b.min };
            max_ptr.* = if (b.max > 0) .{ .px = b.max } else .auto;
            if (!has_parent) {
                dim_ptr.* = .{ .percent = 1.0 };
            } else if (is_main) {
                dim_ptr.* = .auto;
                s.flex_grow = 1;
                s.flex_shrink = 1;
                s.flex_basis = if (parent_definite_main) .{ .px = 0 } else .auto;
            } else if (parent_cross_aligned and b.max > 0) {
                dim_ptr.* = .{ .percent = 1.0 };
            } else {
                dim_ptr.* = .auto;
                s.align_self = .stretch;
            }
        },
        .percent => {
            dim_ptr.* = .{ .percent = axis.size.percent };
            min_ptr.* = .{ .px = 0 };
            if (is_main) {
                s.flex_grow = 0;
                s.flex_shrink = 0;
            }
        },
    }
}

fn apply_floating_axis(
    s: *levi.Style,
    axis: layout_types.SizingAxis,
    is_width: bool,
    anchor_dim: f32,
) void {
    const dim_ptr = if (is_width) &s.width else &s.height;
    const min_ptr = if (is_width) &s.min_width else &s.min_height;
    const max_ptr = if (is_width) &s.max_width else &s.max_height;

    switch (axis.type) {
        .fixed => {
            const v = @max(0, axis.size.min_max.min);
            dim_ptr.* = .{ .px = v };
            min_ptr.* = .{ .px = v };
            max_ptr.* = .{ .px = v };
        },
        .fit => {
            const b = axis.size.min_max;
            dim_ptr.* = .auto;
            min_ptr.* = .{ .px = b.min };
            max_ptr.* = if (b.max > 0) .{ .px = b.max } else .auto;
        },
        .grow => {
            const b = axis.size.min_max;
            min_ptr.* = .{ .px = b.min };
            max_ptr.* = if (b.max > 0) .{ .px = b.max } else .auto;
            dim_ptr.* = .{ .px = @max(0, anchor_dim) };
        },
        .percent => {
            dim_ptr.* = .{ .px = @max(0, anchor_dim * axis.size.percent) };
            min_ptr.* = .{ .px = 0 };
        },
    }
}

fn invalid_percent(axis: layout_types.SizingAxis) bool {
    return axis.type == .percent and (axis.size.percent > 1.0 or axis.size.percent < 0.0);
}

// --- Text measurement & wrapping ---

fn pack_font_key(
    data: UserData,
    wrap: layout_types.TextWrapMode,
    alignment: layout_types.TextAlignment,
) u32 {
    return (@as(u32, @backingInt(data.role))) |
        (@as(u32, @backingInt(data.type_style)) << 4) |
        (@as(u32, @backingInt(data.icon)) << 8) |
        (@as(u32, @backingInt(data.icon_size)) << 16) |
        (@as(u32, @backingInt(data.text_width)) << 20) |
        (@as(u32, @backingInt(wrap)) << 22) |
        (@as(u32, @backingInt(alignment)) << 24);
}

const PRE_MEASURE_FLAG: u32 = 0x8000_0000;

inline fn node_id_path(id: Id, parent_path: u64, sibling_ordinal: u32) u64 {
    if (id != .none) return @backingInt(id);
    var h = parent_path ^ (@as(u64, sibling_ordinal) *% 0x9e3779b97f4a7c15);
    h ^= h >> 30;
    h *%= 0xbf58476d1ce4e5b9;
    h ^= h >> 27;
    h *%= 0x94d049bb133111eb;
    h ^= h >> 31;
    return if (h == 0) 1 else h;
}

inline fn make_pre_measure_key(
    id_path: u64,
    content_hash: u64,
    font_key: u32,
    scale_factor: f32,
) levi.MeasureCacheKey {
    return levi.MeasureCacheKey.make(.{
        .key = .{
            .id = id_path,
            .content_version = content_hash,
            .font_key = font_key,
        },
        .known_width = null,
        .known_height = null,
        .avail_width = .max_content,
        .avail_height = .max_content,
        .run_mode = .compute_size,
    }, scale_factor);
}

fn measure_newlines_size(
    ctx: *const Context,
    m: context.MeasureText,
    data: UserData,
    bytes: []const u8,
) Size {
    const kind: metrics.LabelType = .{ .role = data.role, .style = data.type_style };
    const line_h = measure_line_height(m, kind, ctx.metrics);
    var max_w: f32 = 0;
    var lines: u32 = 0;
    var pos: usize = 0;
    while (pos <= bytes.len) {
        const nl = std.mem.findScalarPos(u8, bytes, pos, '\n') orelse bytes.len;
        const seg = bytes[pos..nl];
        const w = measure_segment_width(ctx, m, kind, data, seg, false);
        if (w > max_w) max_w = w;
        lines += 1;
        if (nl == bytes.len) break;
        pos = nl + 1;
    }
    return .{ .width = max_w, .height = line_h * @as(f32, @floatFromInt(lines)) };
}

const FastParaMetrics = struct {
    total_w: f32,
    min_w: f32,
    line_h: f32,
    word_lines: u32,
};

fn compute_fast_para_metrics(
    ctx: *const Context,
    m: context.MeasureText,
    kind: metrics.LabelType,
    bytes: []const u8,
    xs: []const f32,
) FastParaMetrics {
    const line_h = measure_line_height(m, kind, ctx.metrics);
    const total_w = xs_width(xs, 0, bytes.len);
    var min_w: f32 = 0;
    var word_lines: u32 = 0;
    var pos: usize = 0;
    while (pos < bytes.len) {
        const w_start = pos;
        while (pos < bytes.len and bytes[pos] == ' ') pos += 1;
        while (pos < bytes.len and bytes[pos] != ' ') pos += 1;
        const ww = xs_width(xs, w_start, pos);
        if (ww > min_w) min_w = ww;
        word_lines += 1;
        if (pos < bytes.len and bytes[pos] == ' ') pos += 1;
    }
    return .{
        .total_w = total_w,
        .min_w = min_w,
        .line_h = line_h,
        .word_lines = word_lines,
    };
}

fn measure_line_height(
    measure: context.MeasureText,
    kind: metrics.LabelType,
    m: metrics.Metrics,
) f32 {
    const h = measure.label(kind, " ").height;
    return if (h > 0) h else m.line;
}

fn measure_segment_width(
    ctx: *const Context,
    measure: context.MeasureText,
    kind: metrics.LabelType,
    data: UserData,
    seg: []const u8,
    round_complete_label: bool,
) f32 {
    if (seg.len == 0) return 0;
    const raw = measure.label(kind, seg).width;
    if (round_complete_label and ctx.metrics.density > 0 and data.text_width == .label) {
        return ctx.metrics.text_width(raw);
    }
    return raw;
}

fn measure_callback(ptr: *anyopaque, req: levi.MeasureRequest) levi.MeasureResult {
    const bridge: *const MeasureBridge = @ptrCast(@alignCast(ptr));
    const ctx = bridge.ctx;
    const frame = bridge.frame;

    const id: Id = @fromBackingInt(req.key.id);
    const decl = ctx.ids.getPtr(id) orelse return .{};
    const node_idx = decl.layout_id;
    if (node_idx == NONE or node_idx >= frame.nodes_len) return .{};

    const node = frame.nodes[node_idx];

    // Fast path for pre-warmed single-paragraph `.words` text (answers max_content, min_content,
    // and single-line-fit queries without touching ParaCache or WordWrapIter).
    const max_w_opt: ?f32 = req.known_width orelse switch (req.avail_width) {
        .definite => |w| w,
        .max_content => null,
        .min_content => 0,
    };
    const need_min_content = req.avail_width == .min_content;

    if (node.flags.has_fast_text) {
        if (max_w_opt == null) {
            return .{
                .width = node.text_w,
                .height = node.text_line_h,
                .min_content_width = node.text_min_w,
                .max_content_width = node.text_w,
            };
        }
        if (need_min_content) {
            return .{
                .width = node.text_min_w,
                .height = node.text_line_h * @as(f32, @floatFromInt(node.text_min_lines)),
                .min_content_width = node.text_min_w,
                .max_content_width = node.text_w,
            };
        }
        if (max_w_opt.? + 0.001 >= node.text_w) {
            return .{
                .width = node.text_w,
                .height = node.text_line_h,
                .min_content_width = node.text_min_w,
                .max_content_width = node.text_w,
            };
        }
    }

    const data: UserData = if (node.data_index == .none)
        .{}
    else
        ctx.data.items[@backingInt(node.data_index)];

    if (data.icon != .none and ctx.metrics.unit == .pixel) {
        const side = data.icon_size.pixels(data.icon) * ctx.metrics.line / 20;
        return .{
            .width = side,
            .height = side,
            .min_content_width = side,
            .max_content_width = side,
        };
    }

    const measure = ctx.measure orelse return .{};
    const kind: metrics.LabelType = .{ .role = data.role, .style = data.type_style };
    const span = node.text_span;
    const bytes = ctx.text.items[span.start .. span.start + span.len];

    if (bytes.len == 0) {
        const lh = measure.label(kind, "").height;
        return .{ .width = 0, .height = lh, .min_content_width = 0, .max_content_width = 0 };
    }

    const wrap_mode = node.text_wrap();
    if (wrap_mode == .none) {
        var sz = measure.label(kind, bytes);
        if (ctx.metrics.density > 0 and data.text_width == .label) {
            sz.width = ctx.metrics.text_width(sz.width);
        }
        return .{
            .width = sz.width,
            .height = sz.height,
            .min_content_width = sz.width,
            .max_content_width = sz.width,
        };
    }

    const line_h = if (node.flags.has_fast_text)
        node.text_line_h
    else
        measure_line_height(measure, kind, ctx.metrics);

    if (wrap_mode == .newlines) {
        var max_w: f32 = 0;
        var lines: u32 = 0;
        var pos: usize = 0;
        while (pos <= bytes.len) {
            const nl = std.mem.findScalarPos(u8, bytes, pos, '\n') orelse bytes.len;
            const seg = bytes[pos..nl];
            const w = measure_segment_width(ctx, measure, kind, data, seg, false);
            if (w > max_w) max_w = w;
            lines += 1;
            if (nl == bytes.len) break;
            pos = nl + 1;
        }
        return .{
            .width = max_w,
            .height = line_h * @as(f32, @floatFromInt(lines)),
            .min_content_width = max_w,
            .max_content_width = max_w,
        };
    }

    // Word-wrapping mode (`.words`).
    var out_w: f32 = 0;
    var lines: u32 = 0;
    var max_unwrapped_w: f32 = 0;
    var min_word_w: f32 = 0;

    var para_start: usize = 0;
    while (para_start <= bytes.len) {
        const para_end = std.mem.findScalarPos(u8, bytes, para_start, '\n') orelse bytes.len;
        const para = bytes[para_start..para_end];
        if (para.len == 0) {
            lines += 1;
        } else if (measure.para_advances(kind, para)) |xs| {
            if (max_w_opt == null) {
                const w = xs_width(xs, 0, para.len);
                if (w > out_w) out_w = w;
                if (w > max_unwrapped_w) max_unwrapped_w = w;
                lines += 1;
            } else if (need_min_content) {
                var pos: usize = 0;
                while (pos < para.len) {
                    const w_start = pos;
                    while (pos < para.len and para[pos] == ' ') pos += 1;
                    while (pos < para.len and para[pos] != ' ') pos += 1;
                    const ww = xs_width(xs, w_start, pos);
                    if (ww > out_w) out_w = ww;
                    if (ww > min_word_w) min_word_w = ww;
                    lines += 1;
                    if (pos < para.len and para[pos] == ' ') pos += 1;
                }
            } else {
                var iter = WordWrapIter.init_xs(ctx, measure, kind, data, para, max_w_opt.?, xs);
                while (iter.next()) |line| {
                    if (line.width > out_w) out_w = line.width;
                    lines += 1;
                }
            }
        } else if (max_w_opt == null) {
            const w = measure_segment_width(ctx, measure, kind, data, para, false);
            if (w > out_w) out_w = w;
            if (w > max_unwrapped_w) max_unwrapped_w = w;
            lines += 1;
        } else {
            var iter = WordWrapIter.init(ctx, measure, kind, data, para, max_w_opt.?);
            while (iter.next()) |line| {
                if (line.width > out_w) out_w = line.width;
                if (need_min_content and line.width > min_word_w) min_word_w = line.width;
                lines += 1;
            }
        }
        if (para_end == bytes.len) break;
        para_start = para_end + 1;
    }

    const total_h = line_h * @as(f32, @floatFromInt(lines));
    return .{
        .width = out_w,
        .height = total_h,
        .min_content_width = if (need_min_content) min_word_w else out_w,
        .max_content_width = if (max_w_opt == null) max_unwrapped_w else out_w,
    };
}

fn xs_width(xs: []const f32, start: usize, end: usize) f32 {
    if (end <= start) return 0;
    const x0: f32 = if (start == 0) 0 else xs[start - 1];
    return @max(0, xs[end - 1] - x0);
}

const WrappedLine = struct {
    start: usize,
    len: usize,
    width: f32,
};

/// Iterative word-wrapper for one newline-free paragraph, with the `.words` break rules:
/// splits only on ASCII `' '`, keeps at least one word per line (never breaks mid-word), trims
/// the separating space at soft wrap breaks, and uses `MeasureText.fit_from` (`ParaCache`) when
/// available for O(len) shaping-free wrapping.
const WordWrapIter = struct {
    ctx: *const Context,
    measure: context.MeasureText,
    kind: metrics.LabelType,
    data: UserData,
    para: []const u8,
    max_width: f32,
    pos: usize = 0,
    done: bool = false,
    space_w: ?f32 = null,
    xs: ?[]const f32 = null,

    fn init(
        ctx: *const Context,
        measure: context.MeasureText,
        kind: metrics.LabelType,
        data: UserData,
        para: []const u8,
        max_width: f32,
    ) WordWrapIter {
        return .{
            .ctx = ctx,
            .measure = measure,
            .kind = kind,
            .data = data,
            .para = para,
            .max_width = max_width,
            .xs = measure.para_advances(kind, para),
        };
    }

    fn init_xs(
        ctx: *const Context,
        measure: context.MeasureText,
        kind: metrics.LabelType,
        data: UserData,
        para: []const u8,
        max_width: f32,
        xs: []const f32,
    ) WordWrapIter {
        return .{
            .ctx = ctx,
            .measure = measure,
            .kind = kind,
            .data = data,
            .para = para,
            .max_width = max_width,
            .xs = xs,
        };
    }

    fn next(self: *WordWrapIter) ?WrappedLine {
        if (self.done or self.pos >= self.para.len) return null;

        const budget = self.max_width + 0.001;

        // O(len) cumulative-advance path (`ParaCache`): zero shaping and zero hash lookups.
        if (self.xs) |xs| {
            const start = self.pos;
            const total_w = xs_width(xs, start, self.para.len);
            if (total_w <= budget) {
                self.pos = self.para.len;
                self.done = true;
                return .{ .start = start, .len = self.para.len - start, .width = total_w };
            }
            var cur = start;
            while (cur < self.para.len and self.para[cur] == ' ') cur += 1;
            while (cur < self.para.len and self.para[cur] != ' ') cur += 1;
            var line_end = cur;

            while (cur < self.para.len) {
                const sp_start = cur;
                while (cur < self.para.len and self.para[cur] == ' ') cur += 1;
                if (cur >= self.para.len) {
                    if (xs_width(xs, start, cur) <= budget) {
                        line_end = cur;
                    }
                    self.pos = self.para.len;
                    self.done = true;
                    return .{
                        .start = start,
                        .len = line_end - start,
                        .width = xs_width(xs, start, line_end),
                    };
                }
                while (cur < self.para.len and self.para[cur] != ' ') cur += 1;
                if (xs_width(xs, start, cur) <= budget) {
                    line_end = cur;
                } else {
                    self.pos = sp_start + 1;
                    return .{
                        .start = start,
                        .len = line_end - start,
                        .width = xs_width(xs, start, line_end),
                    };
                }
            }
            self.pos = self.para.len;
            self.done = true;
            return .{
                .start = start,
                .len = line_end - start,
                .width = xs_width(xs, start, line_end),
            };
        }

        // Fast path via `MeasureText.fit_from` (custom renderers without `para_advances`).
        if (self.measure.fit_from(self.kind, self.para, self.pos, budget)) |fit| {
            const rem = self.para.len - self.pos;
            if (fit.len >= rem) {
                const start = self.pos;
                self.pos = self.para.len;
                self.done = true;
                return .{ .start = start, .len = rem, .width = fit.width };
            }
            const limit = self.pos + fit.len;
            // Check if the character right after `limit` is a space (whole word fit).
            if (limit > self.pos and self.para[limit] == ' ') {
                const start = self.pos;
                var end = limit;
                while (end > start and self.para[end - 1] == ' ') end -= 1;
                const width = if (end == limit)
                    fit.width
                else
                    self.measure.label(self.kind, self.para[start..end]).width;
                self.pos = limit + 1;
                if (self.pos >= self.para.len) self.done = true;
                return .{ .start = start, .len = end - start, .width = width };
            }
            // Otherwise find the last space within `para[pos..limit]`.
            if (std.mem.lastIndexOfScalar(u8, self.para[self.pos..limit], ' ')) |rel_sp| {
                const start = self.pos;
                const sp_idx = start + rel_sp;
                var end = sp_idx;
                while (end > start and self.para[end - 1] == ' ') end -= 1;
                if (end > start) {
                    const width = self.measure.label(self.kind, self.para[start..end]).width;
                    self.pos = sp_idx + 1;
                    if (self.pos >= self.para.len) self.done = true;
                    return .{ .start = start, .len = end - start, .width = width };
                }
            }
            // First word exceeds `max_width`: emit the whole unbroken word.
            const start = self.pos;
            var word_end = start;
            while (word_end < self.para.len and self.para[word_end] == ' ') word_end += 1;
            while (word_end < self.para.len and self.para[word_end] != ' ') word_end += 1;
            const width = self.measure.label(self.kind, self.para[start..word_end]).width;
            self.pos = if (word_end < self.para.len and self.para[word_end] == ' ')
                word_end + 1
            else
                word_end;
            if (self.pos >= self.para.len) self.done = true;
            return .{ .start = start, .len = word_end - start, .width = width };
        }

        // Fallback path (TUI / testing renderer without `fit_from`).
        const start = self.pos;
        const rest = self.para[start..];
        const whole_w = self.measure.label(self.kind, rest).width;
        if (whole_w <= budget) {
            self.pos = self.para.len;
            self.done = true;
            return .{ .start = start, .len = rest.len, .width = whole_w };
        }

        const sp_w = self.space_w orelse blk: {
            const w = self.measure.label(self.kind, " ").width;
            self.space_w = w;
            break :blk w;
        };

        var cur = start;
        var line_end = start;
        var line_w: f32 = 0;

        // Always take at least the first word (including any leading spaces).
        while (cur < self.para.len and self.para[cur] == ' ') {
            cur += 1;
            line_w += sp_w;
        }
        const first_word_start = cur;
        while (cur < self.para.len and self.para[cur] != ' ') cur += 1;
        if (cur > first_word_start) {
            line_w += self.measure.label(self.kind, self.para[first_word_start..cur]).width;
        }
        line_end = cur;

        while (cur < self.para.len) {
            const sp_start = cur;
            var spaces_w: f32 = 0;
            while (cur < self.para.len and self.para[cur] == ' ') {
                cur += 1;
                spaces_w += sp_w;
            }
            if (cur >= self.para.len) {
                if (line_w + spaces_w <= budget) {
                    line_end = cur;
                    line_w += spaces_w;
                }
                self.pos = self.para.len;
                self.done = true;
                return .{ .start = start, .len = line_end - start, .width = line_w };
            }
            const word_start = cur;
            while (cur < self.para.len and self.para[cur] != ' ') cur += 1;
            const word_w = self.measure.label(self.kind, self.para[word_start..cur]).width;
            if (line_w + spaces_w + word_w <= budget) {
                line_w += spaces_w + word_w;
                line_end = cur;
            } else {
                self.pos = sp_start + 1;
                return .{
                    .start = start,
                    .len = line_end - start,
                    .width = self.measure.label(self.kind, self.para[start..line_end]).width,
                };
            }
        }

        self.pos = self.para.len;
        self.done = true;
        return .{
            .start = start,
            .len = line_end - start,
            .width = self.measure.label(self.kind, self.para[start..line_end]).width,
        };
    }
};

// --- Command emission helpers ---

/// The bands under the bytes `span` of one line, placed by the advance of the text before them.
fn emit_text_marks(
    ctx: *Context,
    data: UserData,
    span: Span,
    box: Rect,
    z: i16,
) context.Error!void {
    const measure = ctx.measure.?;
    const kind: metrics.LabelType = .{ .role = data.role, .style = data.type_style };
    const line = ctx.text.items[span.start..][0..span.len];
    assert(span.start >= data.contents.start);
    const base = span.start - data.contents.start;
    const count = data.marks.len / @sizeOf(command.TextMark);
    for (0..count) |i| {
        const at = data.marks.start + i * @sizeOf(command.TextMark);
        const bytes = ctx.text.items[at..][0..@sizeOf(command.TextMark)];
        const mark = std.mem.bytesToValue(command.TextMark, bytes);
        const lo = @min(mark.start -| base, span.len);
        const hi = @min(mark.end -| base, span.len);
        if (lo >= hi) continue;
        const left = if (lo == 0) 0 else measure.label(kind, line[0..lo]).width;
        const right = if (hi == span.len) box.width else measure.label(kind, line[0..hi]).width;
        const color: command.ColorToken = @fromBackingInt(@as(
            @typeInfo(command.ColorToken).@"enum".tag_type,
            @intCast(mark.token),
        ));
        try append_cmd(ctx, .{
            .box = .{
                .x = box.x + left,
                .y = box.y,
                .width = right - left,
                .height = box.height,
            },
            .z = z,
            .data = .none,
            .kind = .{ .rectangle = .{ .color = ctx.options.theme.rgba(color) } },
        });
    }
}
fn emit_text_line(
    ctx: *Context,
    data_index: DataIndex,
    data: UserData,
    span: Span,
    box: Rect,
    z: i16,
    color: command.Rgba,
) context.Error!void {
    if (data.marks.len > 0) try emit_text_marks(ctx, data, span, box, z);
    const item: Command = .{
        .box = box,
        .z = z,
        .data = data_index,
        .kind = .{ .text = .{
            .text = span,
            .color = color,
            .ink_slot = context.ink_slot_of(ctx, data, box),
        } },
    };
    try append_cmd(ctx, item);

    if (data_index != .none) {
        if (data.shine) |sweep| {
            const left = sweep.left(box.width);
            if (left < box.width and left + sweep.width > 0) {
                var overlay = item;
                overlay.kind = .{ .custom = .{ .shimmer = .{
                    .sweep = sweep,
                    .text = span,
                    .base = color,
                    .peak = ctx.options.theme.rgba(.strong),
                } } };
                try append_cmd(ctx, overlay);
            }
        }
    }
}

fn append_cmd(ctx: *Context, item: Command) context.Error!void {
    if (ctx.commands.items.len >= ctx.options.commands_max) return error.CommandsFull;
    ctx.commands.appendAssumeCapacity(item);
}

fn resolve_image_data(ctx: *const Context, data_index: DataIndex, box: *Rect) command.Image {
    if (data_index != .none) {
        if (ctx.data.items[@backingInt(data_index)].image) |image| {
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
    return .{};
}

fn collect_scroll_viewports(ctx: *const Context) ScrollViewportState {
    var state: ScrollViewportState = .{};
    if (ctx.scroll_viewport_count > 0) {
        for (ctx.scroll_viewports[0..ctx.scroll_viewport_count]) |v| {
            state.boxes[state.count] = ctx.box_of(v.id);
            state.offsets[state.count] = v.offset_y;
            state.count += 1;
        }
    } else if (ctx.scroll_viewport) |v| {
        state.boxes[0] = ctx.box_of(v.id);
        state.offsets[0] = v.offset_y;
        state.count = 1;
    }
    return state;
}

fn note_scroll_hint(
    viewports: *ScrollViewportState,
    hints: *command.ScrollHints,
    box: Rect,
) void {
    for (0..viewports.count) |slot| {
        if (viewports.added[slot]) continue;
        if (viewports.boxes[slot]) |vbox| {
            if (std.meta.eql(vbox, box)) {
                hints.add(.{ .box = vbox, .offset_y = viewports.offsets[slot] });
                viewports.added[slot] = true;
            }
        }
    }
}

fn attach_point_offset(ap: layout_types.AttachPoint, w: f32, h: f32) [2]f32 {
    return switch (ap) {
        .left_top => .{ 0, 0 },
        .left_center => .{ 0, h * 0.5 },
        .left_bottom => .{ 0, h },
        .center_top => .{ w * 0.5, 0 },
        .center_center => .{ w * 0.5, h * 0.5 },
        .center_bottom => .{ w * 0.5, h },
        .right_top => .{ w, 0 },
        .right_center => .{ w, h * 0.5 },
        .right_bottom => .{ w, h },
    };
}

fn align_offset_x(alignment: layout_types.TextAlignment, box_w: f32, line_w: f32) f32 {
    return switch (alignment) {
        .left => 0,
        .center => (box_w - line_w) * 0.5,
        .right => box_w - line_w,
    };
}

fn rgba_from_layout(color: layout_types.Color) command.Rgba {
    return .{
        .r = @intFromFloat(color.r),
        .g = @intFromFloat(color.g),
        .b = @intFromFloat(color.b),
        .a = @intFromFloat(color.a),
    };
}

fn rects_overlap(a: Rect, b: Rect) bool {
    return a.x < b.x + b.width and a.x + a.width > b.x and
        a.y < b.y + b.height and a.y + a.height > b.y;
}

fn resolve_empty_floating_axis(axis: layout_types.SizingAxis, anchor_dim: f32, pad: f32) f32 {
    return switch (axis.type) {
        .fixed => @max(pad, @max(0, axis.size.min_max.min)),
        .fit => blk: {
            const b = axis.size.min_max;
            var v = @max(pad, b.min);
            if (b.max > 0) v = @min(v, @max(pad, b.max));
            break :blk v;
        },
        .grow => blk: {
            const b = axis.size.min_max;
            var v = @max(pad, @max(0, anchor_dim));
            if (b.min > 0) v = @max(v, b.min);
            if (b.max > 0) v = @min(v, @max(pad, b.max));
            break :blk v;
        },
        .percent => @max(pad, @max(0, anchor_dim * axis.size.percent)),
    };
}
