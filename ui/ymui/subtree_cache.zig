//! Layer 3 bounded subtree cache (docs/design/levi.md §5.3).
//! Owned by `Context` (L1) and exposed to screens via `titan.cached` (L3) and `Context.cached`
//! (L1). Pre-allocates a bounded FIFO ring replay arena at `Context.create` time so steady-state
//! frames perform zero heap allocations.
//!
//! On a valid hit, skips `body`, emits pinned Levi proxy leaf slot(s) with stored geometry, and
//! replays recorded render commands, hit boxes, probes, focus tab stops, declarations, tags, and
//! a11y metadata shifted by the exact origin delta while touching every accessed `state.zig` key.

const std = @import("std");
const levi = @import("levi");
const command = @import("command.zig");
const context = @import("context.zig");
const event_file = @import("event.zig");
const focus = @import("focus.zig");
const hit_area = @import("hit_area.zig");
const id_file = @import("id.zig");
const layer_file = @import("layer.zig");
const metrics = @import("metrics.zig");
const state_file = @import("state.zig");

const Allocator = std.mem.Allocator;
const Context = context.Context;
const Id = id_file.Id;
const Rect = metrics.Rect;
const Point = metrics.Point;
const Span = event_file.Span;
const Layer = layer_file.Layer;
const assert = std.debug.assert;

pub const SUBTREE_SLOTS_MAX: u16 = 512;
pub const NEST_MAX: usize = 8;
pub const TOP_CHILDREN_MAX: usize = 16;
pub const ACTIVE_REPLAYS_MAX: usize = 512;
pub const ACTIVE_RECORDS_MAX: usize = 256;
pub const PENDING_STATES_MAX: usize = 64;
const NONE_U16: u16 = std.math.maxInt(u16);
const NONE_U32: u32 = std.math.maxInt(u32);

/// Public cache key passed by callers of `titan.cached` / `ctx.cached`.
pub const CachedKey = struct {
    id: Id,
    version: u64,
    /// Definite sizing constraints that determine this subtree's outer box.
    constraints: levi.Constraints = .{},
};

pub const Stats = struct {
    hits: u64 = 0,
    misses: u64 = 0,
    bypasses: u64 = 0,
    evictions: u64 = 0,
    frame_hits: u32 = 0,
    frame_misses: u32 = 0,
    frame_bypasses: u32 = 0,
    live_entries: u32 = 0,
    slot_capacity: u32 = 0,
    memory_bytes: usize = 0,
};

pub const HitRecord = struct {
    id: Id,
    rel_box: Rect,
};

pub const AccessedState = struct {
    key: state_file.Key,
    value_hash: u64,
};

pub const TopChild = struct {
    width: f32,
    height: f32,
    rel_x: f32,
    rel_y: f32,
    margin: [4]f32 = .{ 0, 0, 0, 0 },
    has_margin: bool = false,
};

/// Automatically synthesized interactive state of a cached subtree (docs/design/levi.md §5.3).
pub const InteractiveStamp = struct {
    focused_inside: Id = .none,
    focus_ring: bool = false,
    pointer_in_box: bool = false,
    pointer_down: bool = false,
    pointer_x_bits: u32 = 0,
    pointer_y_bits: u32 = 0,

    pub fn eql(a: InteractiveStamp, b: InteractiveStamp) bool {
        return a.focused_inside == b.focused_inside and
            a.focus_ring == b.focus_ring and
            a.pointer_in_box == b.pointer_in_box and
            a.pointer_down == b.pointer_down and
            a.pointer_x_bits == b.pointer_x_bits and
            a.pointer_y_bits == b.pointer_y_bits;
    }
};

const RingSpan = struct {
    start: u32 = 0,
    len: u32 = 0,
};

const RingCursor = struct {
    head: u32 = 0,
    tail: u32 = 0,
    cap: u32 = 0,

    fn reset(self: *RingCursor) void {
        self.head = 0;
        self.tail = 0;
    }

    fn can_fit(self: *const RingCursor, need: u32, fifo_empty: bool) bool {
        if (need == 0) return true;
        if (need > self.cap / 2) return false;
        if (fifo_empty) return true;
        if (self.tail >= self.head) {
            if (self.tail + need <= self.cap) return true;
            // Wrap to 0: keep tail strictly below head so tail == head never aliases full.
            return need < self.head;
        }
        return self.tail + need < self.head;
    }

    fn alloc_checked(self: *RingCursor, need: u32, fifo_empty: bool) u32 {
        if (need == 0) return self.tail;
        if (fifo_empty) {
            self.head = 0;
            self.tail = need;
            return 0;
        }
        if (self.tail >= self.head) {
            if (self.tail + need <= self.cap) {
                const start = self.tail;
                self.tail = start + need;
                return start;
            }
            assert(need < self.head);
            self.tail = need;
            return 0;
        }
        assert(self.tail + need < self.head);
        const start = self.tail;
        self.tail = start + need;
        return start;
    }
};

const RingNeeds = struct {
    data: u32 = 0,
    cmd: u32 = 0,
    hit: u32 = 0,
    stop: u32 = 0,
    probe: u32 = 0,
    state: u32 = 0,
    text: u32 = 0,
};

const RingStarts = struct {
    data: u32,
    cmd: u32,
    hit: u32,
    stop: u32,
    probe: u32,
    state: u32,
    text: u32,
};

const SubtreeEntry = struct {
    id: Id = .none,
    version: u64 = 0,
    constraints: levi.Constraints = .{},
    scope_hash: u64 = 0,
    style_hash: u64 = 0,
    interactive_bloom: u64 = 0,
    recorded_stamp: InteractiveStamp = .{},

    recorded_origin: [2]f32 = .{ 0, 0 },
    last_origin: [2]f32 = .{ 0, 0 },
    recorded_origin_phase: [2]f32 = .{ 0, 0 },
    recorded_box: Rect = .{},
    rel_bounds: Rect = .{},
    recorded_clip_rel: Rect = .{},
    was_clipped: bool = false,
    has_inner_scissor: bool = false,
    has_paint_inset: bool = false,
    has_probes: bool = false,
    has_snap_fill: bool = false,

    top_count: u8 = 0,
    top_children: [TOP_CHILDREN_MAX]TopChild = undefined,

    data_span: RingSpan = .{},
    cmd_span: RingSpan = .{},
    hit_span: RingSpan = .{},
    stop_span: RingSpan = .{},
    probe_span: RingSpan = .{},
    state_span: RingSpan = .{},
    text_span: RingSpan = .{},

    in_use: bool = false,
    valid: bool = false,
    bypass_next: bool = false,
    last_frame_used: u64 = 0,
};

const FrameCursors = struct {
    data: u32 = 0,
    stops: u32 = 0,
    text: u32 = 0,
    probes: u32 = 0,
    tags: u32 = 0,
    layers: u32 = 0,
    floats: u32 = 0,
    scrolls: u8 = 0,
    scroll_viewports: u8 = 0,
    drags: u8 = 0,
    shapes: u32 = 0,
    nodes: u32 = 0,
    slot_stack: u32 = 0,
    caret_owner: Id = .none,
    has_caret: bool = false,
    refresh_present: bool = false,
    wake_at_ms: ?u64 = null,
    anim_signals: u32 = 0,
    tooltip_present: bool = false,
    redo: bool = false,
    motion_scope: context.MotionScope = .probes,
    fn capture(ctx: *const Context) FrameCursors {
        return .{
            .data = @intCast(ctx.data.items.len),
            .stops = @intCast(ctx.tabs.stops.items.len),
            .text = @intCast(ctx.text.items.len),
            .probes = @intCast(ctx.probes.items.len),
            .tags = @intCast(ctx.tags.items.len),
            .layers = @intCast(ctx.layer_ids.items.len),
            .floats = ctx.levi_frame.floats_len,
            .scrolls = ctx.scroll_entry_count,
            .scroll_viewports = ctx.scroll_viewport_count,
            .drags = ctx.drag_id_count,
            .shapes = @intCast(ctx.canvas.shapes.items.len),
            .nodes = ctx.levi_frame.nodes_len,
            .slot_stack = ctx.levi_frame.slot_stack_len,
            .caret_owner = ctx.caret_owner,
            .has_caret = ctx.extras.caret != null,
            .refresh_present = ctx.refresh_source != null,
            .wake_at_ms = ctx.wake_at_ms,
            .anim_signals = ctx.anim_signal_count,
            .tooltip_present = ctx.tooltip_request != null,
            .redo = ctx.redo,
            .motion_scope = ctx.motion_scope,
        };
    }
};

const ActiveRecord = struct {
    id: Id = .none,
    version: u64 = 0,
    constraints: levi.Constraints = .{},
    scope_hash: u64 = 0,
    style_hash: u64 = 0,
    start: FrameCursors = .{},
    end: FrameCursors = .{},
    first_node: u32 = NONE_U32,
    last_node: u32 = NONE_U32,
    top_count: u8 = 0,
    top_nodes: [TOP_CHILDREN_MAX]u32 = undefined,
    cmd_start: u32 = NONE_U32,
    cmd_end: u32 = NONE_U32,
    enclosing_clip: Rect = .{},
    has_clip: bool = false,
    aborted: bool = false,
    state_start: u16 = 0,
    state_count: u16 = 0,
    recorded_pointer_pos: Point = .{ .x = -1, .y = -1 },
    recorded_pointer_down: bool = false,
};

const ActiveReplay = struct {
    entry_slot: u16 = NONE_U16,
    first_data: u32 = 0,
    first_text: u32 = 0,
    first_probe: u32 = 0,
    probe_count: u32 = 0,
    marker_node: u32 = NONE_U32,
    top_count: u8 = 0,
    top_nodes: [TOP_CHILDREN_MAX]u32 = undefined,
    mismatched: bool = false,
};

const PendingStateAccess = struct {
    key: state_file.Key,
    hash_before: ?u64,
};

/// Bounded Layer 3 subtree cache owned by `Context`.
pub const Store = struct {
    entries: []SubtreeEntry,
    /// Open-addressed hash table (`Id -> entry index` or `NONE_U16`), length is power of 2.
    index: []u16,
    index_mask: usize,
    /// Circular FIFO queue of allocated entry slots for oldest-first eviction.
    fifo: []u16,
    fifo_head: u32 = 0,
    fifo_tail: u32 = 0,
    fifo_len: u32 = 0,
    live_count: u32 = 0,
    free_slots: []u16,
    free_len: u32 = 0,

    // Bounded pre-allocated replay pools (0 heap allocs/frame).
    data_pool: []command.UserData,
    decl_pool: []context.Declaration,
    cmd_pool: []command.Command,
    hit_pool: []HitRecord,
    stop_pool: []focus.TabStop,
    probe_pool: []context.Probe,
    state_pool: []AccessedState,
    text_pool: []u8,

    data_ring: RingCursor,
    cmd_ring: RingCursor,
    hit_ring: RingCursor,
    stop_ring: RingCursor,
    probe_ring: RingCursor,
    state_ring: RingCursor,
    text_ring: RingCursor,

    // Per-frame active records and replays (pre-allocated, 0 heap allocs/frame).
    records: [ACTIVE_RECORDS_MAX]ActiveRecord = undefined,
    records_len: u16 = 0,
    record_stack: [NEST_MAX]u16 = undefined,
    record_depth: u8 = 0,

    replays: [ACTIVE_REPLAYS_MAX]ActiveReplay = undefined,
    replays_len: u16 = 0,

    pending_states: [PENDING_STATES_MAX]PendingStateAccess = undefined,
    pending_states_len: u16 = 0,

    /// Replayed element hit boxes for the current frame, checked by `Context.box_of`.
    boxes: std.hash_map.Auto(Id, Rect) = .empty,

    // Environment tracking for O(1) bulk invalidation.
    last_density: f32 = 0,
    last_line: f32 = 0,
    last_unit: metrics.Unit = .cell,
    last_measure_gen: u32 = 0,
    last_theme: command.Theme = .default,
    last_reduce_motion: bool = false,
    last_shadows: bool = true,
    env_initialized: bool = false,

    bypass: bool = false,
    stats: Stats = .{},

    pub fn init(gpa: Allocator, elements_max: u32) error{OutOfMemory}!Store {
        // Scale bounded pools cleanly for small unit-test Contexts while giving production GUI
        const full = elements_max >= 2048;
        const slot_cap: u16 = if (full) SUBTREE_SLOTS_MAX else 64;
        const table_cap: usize = @as(usize, slot_cap) * 2;
        const data_cap: u32 = if (full) 4096 else 512;
        const cmd_cap: u32 = if (full) 8192 else 1024;
        const hit_cap: u32 = if (full) 4096 else 512;
        const stop_cap: u32 = if (full) 1024 else 128;
        const probe_cap: u32 = if (full) 2048 else 256;
        const state_cap: u32 = if (full) 1024 else 128;
        const text_cap: u32 = if (full) 256 * 1024 else 16 * 1024;
        const boxes_cap: u32 = @max(elements_max, 64);
        const entries = try gpa.alloc(SubtreeEntry, slot_cap);
        errdefer gpa.free(entries);
        @memset(entries, .{});

        const index = try gpa.alloc(u16, table_cap);
        errdefer gpa.free(index);
        @memset(index, NONE_U16);

        const fifo = try gpa.alloc(u16, slot_cap);
        errdefer gpa.free(fifo);

        const free_slots = try gpa.alloc(u16, slot_cap);
        errdefer gpa.free(free_slots);
        for (0..slot_cap) |i| {
            free_slots[i] = @intCast(slot_cap - 1 - i);
        }

        const data_pool = try gpa.alloc(command.UserData, data_cap);
        errdefer gpa.free(data_pool);
        const decl_pool = try gpa.alloc(context.Declaration, data_cap);
        errdefer gpa.free(decl_pool);
        const cmd_pool = try gpa.alloc(command.Command, cmd_cap);
        errdefer gpa.free(cmd_pool);
        const hit_pool = try gpa.alloc(HitRecord, hit_cap);
        errdefer gpa.free(hit_pool);
        const stop_pool = try gpa.alloc(focus.TabStop, stop_cap);
        errdefer gpa.free(stop_pool);
        const probe_pool = try gpa.alloc(context.Probe, probe_cap);
        errdefer gpa.free(probe_pool);
        const state_pool = try gpa.alloc(AccessedState, state_cap);
        errdefer gpa.free(state_pool);
        const text_pool = try gpa.alloc(u8, text_cap);
        errdefer gpa.free(text_pool);

        var boxes: std.hash_map.Auto(Id, Rect) = .empty;
        try boxes.ensureTotalCapacity(gpa, boxes_cap);
        errdefer boxes.deinit(gpa);

        const mem_bytes = entries.len * @sizeOf(SubtreeEntry) +
            index.len * @sizeOf(u16) +
            fifo.len * @sizeOf(u16) +
            free_slots.len * @sizeOf(u16) +
            data_pool.len * @sizeOf(command.UserData) +
            decl_pool.len * @sizeOf(context.Declaration) +
            cmd_pool.len * @sizeOf(command.Command) +
            hit_pool.len * @sizeOf(HitRecord) +
            stop_pool.len * @sizeOf(focus.TabStop) +
            probe_pool.len * @sizeOf(context.Probe) +
            state_pool.len * @sizeOf(AccessedState) +
            text_pool.len;

        return .{
            .entries = entries,
            .index = index,
            .index_mask = table_cap - 1,
            .fifo = fifo,
            .free_slots = free_slots,
            .free_len = slot_cap,
            .data_pool = data_pool,
            .decl_pool = decl_pool,
            .cmd_pool = cmd_pool,
            .hit_pool = hit_pool,
            .stop_pool = stop_pool,
            .probe_pool = probe_pool,
            .state_pool = state_pool,
            .text_pool = text_pool,
            .data_ring = .{ .cap = data_cap },
            .cmd_ring = .{ .cap = cmd_cap },
            .hit_ring = .{ .cap = hit_cap },
            .stop_ring = .{ .cap = stop_cap },
            .probe_ring = .{ .cap = probe_cap },
            .state_ring = .{ .cap = state_cap },
            .text_ring = .{ .cap = text_cap },
            .boxes = boxes,
            .stats = .{
                .slot_capacity = slot_cap,
                .memory_bytes = mem_bytes,
            },
        };
    }

    pub fn deinit(self: *Store, gpa: Allocator) void {
        self.boxes.deinit(gpa);
        gpa.free(self.text_pool);
        gpa.free(self.state_pool);
        gpa.free(self.probe_pool);
        gpa.free(self.stop_pool);
        gpa.free(self.hit_pool);
        gpa.free(self.cmd_pool);
        gpa.free(self.decl_pool);
        gpa.free(self.data_pool);
        gpa.free(self.free_slots);
        gpa.free(self.fifo);
        gpa.free(self.index);
        gpa.free(self.entries);
        self.* = undefined;
    }

    pub fn clear(self: *Store) void {
        @memset(self.index, NONE_U16);
        for (self.entries, 0..) |*e, i| {
            e.* = .{};
            self.free_slots[i] = @intCast(self.entries.len - 1 - i);
        }
        self.free_len = @intCast(self.entries.len);
        self.fifo_head = 0;
        self.fifo_tail = 0;
        self.fifo_len = 0;
        self.live_count = 0;
        self.data_ring.reset();
        self.cmd_ring.reset();
        self.hit_ring.reset();
        self.stop_ring.reset();
        self.probe_ring.reset();
        self.state_ring.reset();
        self.text_ring.reset();
        self.stats.live_entries = 0;
    }

    pub fn begin_frame(self: *Store, ctx: *const Context, input: *const context.Input) void {
        const density = if (input.metrics.density > 0) input.metrics.density else 1.0;
        const env_changed = !self.env_initialized or
            self.last_density != density or
            self.last_line != input.metrics.line or
            self.last_unit != input.metrics.unit or
            self.last_measure_gen != input.measure.generation or
            !std.meta.eql(self.last_theme, ctx.options.theme) or
            self.last_reduce_motion != ctx.reduce_motion or
            self.last_shadows != ctx.shadows;

        if (env_changed or self.bypass) {
            self.clear();
            self.last_density = density;
            self.last_line = input.metrics.line;
            self.last_unit = input.metrics.unit;
            self.last_measure_gen = input.measure.generation;
            self.last_theme = ctx.options.theme;
            self.last_reduce_motion = ctx.reduce_motion;
            self.last_shadows = ctx.shadows;
            self.env_initialized = true;
        }

        self.records_len = 0;
        self.record_depth = 0;
        self.replays_len = 0;
        self.pending_states_len = 0;
        self.stats.frame_hits = 0;
        self.stats.frame_misses = 0;
        self.stats.frame_bypasses = 0;
    }

    pub fn cancel(self: *Store) void {
        self.records_len = 0;
        self.record_depth = 0;
        self.replays_len = 0;
        self.pending_states_len = 0;
    }

    pub fn snapshot_stats(self: *const Store) Stats {
        var s = self.stats;
        s.live_entries = self.live_count;
        return s;
    }

    pub inline fn is_recording(self: *const Store) bool {
        return self.record_depth > 0;
    }

    /// Called by `Context.state` / `Context.peek_state` while inside a `cached` recording.
    pub fn note_state_access(
        self: *Store,
        store: *const state_file.Store,
        key: state_file.Key,
    ) void {
        if (self.record_depth == 0) return;
        const rec = &self.records[self.record_stack[self.record_depth - 1]];
        if (rec.aborted) return;
        // Deduplicate within the active record.
        const start = rec.state_start;
        const end = start + rec.state_count;
        for (self.pending_states[start..end]) |item| {
            if (item.key.id == key.id and item.key.slot == key.slot) return;
        }
        if (self.pending_states_len >= PENDING_STATES_MAX) {
            rec.aborted = true;
            return;
        }
        self.pending_states[self.pending_states_len] = .{
            .key = key,
            .hash_before = store.value_hash(key),
        };
        self.pending_states_len += 1;
        rec.state_count += 1;
    }

    /// Called by `LeviFrame.emit_subtree` when entering a node flagged with `has_rec_hook`.
    pub fn on_emit_enter(self: *Store, node_idx: u32, cmd_index: u32, clip_rect: Rect) void {
        for (self.records[0..self.records_len]) |*rec| {
            if (rec.aborted) continue;
            if (rec.first_node == node_idx) {
                rec.cmd_start = cmd_index;
                rec.enclosing_clip = clip_rect;
                rec.has_clip = true;
            }
        }
    }

    /// Called by `LeviFrame.emit_subtree` when exiting a node flagged with `has_rec_hook`.
    pub fn on_emit_exit(self: *Store, node_idx: u32, cmd_index: u32) void {
        for (self.records[0..self.records_len]) |*rec| {
            if (rec.aborted) continue;
            if (rec.last_node == node_idx) {
                rec.cmd_end = cmd_index;
            }
        }
    }

    // --- Open-addressed lookup & FIFO eviction ---

    inline fn mix_id(id: Id) u64 {
        var x: u64 = @backingInt(id);
        x ^= x >> 33;
        x *%= 0xff51afd7ed558ccd;
        x ^= x >> 33;
        x *%= 0xc4ceb9fe1a85ec53;
        x ^= x >> 33;
        return x;
    }

    inline fn bloom_bits(id: Id) u64 {
        const h = mix_id(id);
        const b0: u6 = @truncate(h);
        const b1: u6 = @truncate(h >> 6);
        return (@as(u64, 1) << b0) | (@as(u64, 1) << b1);
    }

    fn lookup_slot(self: *const Store, id: Id) ?u16 {
        if (id == .none or self.live_count == 0) return null;
        var pos: usize = @intCast(mix_id(id) & self.index_mask);
        var probes: usize = 0;
        while (probes <= self.index_mask) : (probes += 1) {
            const slot = self.index[pos];
            if (slot == NONE_U16) return null;
            if (self.entries[slot].id == id) return slot;
            pos = (pos + 1) & self.index_mask;
        }
        return null;
    }

    fn index_insert(self: *Store, id: Id, slot: u16) void {
        var pos: usize = @intCast(mix_id(id) & self.index_mask);
        while (self.index[pos] != NONE_U16) {
            if (self.entries[self.index[pos]].id == id) {
                self.index[pos] = slot;
                return;
            }
            pos = (pos + 1) & self.index_mask;
        }
        self.index[pos] = slot;
    }

    fn index_remove(self: *Store, id: Id) void {
        var pos: usize = @intCast(mix_id(id) & self.index_mask);
        var probes: usize = 0;
        while (probes <= self.index_mask) : (probes += 1) {
            const cur = self.index[pos];
            if (cur == NONE_U16) return;
            if (self.entries[cur].id == id) break;
            pos = (pos + 1) & self.index_mask;
        } else return;

        // Backward-shift deletion preserves linear-probing invariants with zero tombstones.
        var hole = pos;
        var next = (hole + 1) & self.index_mask;
        while (self.index[next] != NONE_U16) {
            const slot = self.index[next];
            const home: usize = @intCast(mix_id(self.entries[slot].id) & self.index_mask);
            const dist_next = (next -% home) & self.index_mask;
            const dist_hole = (hole -% home) & self.index_mask;
            if (dist_hole < dist_next) {
                self.index[hole] = slot;
                hole = next;
            }
            next = (next + 1) & self.index_mask;
        }
        self.index[hole] = NONE_U16;
    }

    fn evict_oldest(self: *Store) void {
        if (self.fifo_len == 0) return;
        const slot = self.fifo[self.fifo_head];
        self.fifo_head = @intCast((self.fifo_head + 1) % self.fifo.len);
        self.fifo_len -= 1;

        const e = &self.entries[slot];
        if (e.valid) {
            self.index_remove(e.id);
            self.live_count -= 1;
            self.stats.evictions += 1;
        }
        e.* = .{};
        self.free_slots[self.free_len] = slot;
        self.free_len += 1;

        self.sync_ring_heads();
    }

    fn sync_ring_heads(self: *Store) void {
        if (self.fifo_len == 0) {
            self.data_ring.reset();
            self.cmd_ring.reset();
            self.hit_ring.reset();
            self.stop_ring.reset();
            self.probe_ring.reset();
            self.state_ring.reset();
            self.text_ring.reset();
            return;
        }
        const oldest = &self.entries[self.fifo[self.fifo_head]];
        self.data_ring.head = oldest.data_span.start;
        self.cmd_ring.head = oldest.cmd_span.start;
        self.hit_ring.head = oldest.hit_span.start;
        self.stop_ring.head = oldest.stop_span.start;
        self.probe_ring.head = oldest.probe_span.start;
        self.state_ring.head = oldest.state_span.start;
        self.text_ring.head = oldest.text_span.start;
    }

    /// Evicts oldest FIFO entries until a slot is free and all 7 rings can fit simultaneously,
    /// then advances every ring cursor atomically so no later eviction can reset an earlier ring.
    fn reserve_rings(self: *Store, needs: RingNeeds) ?RingStarts {
        while (true) {
            const empty = self.fifo_len == 0;
            if (self.free_len > 0 and
                self.data_ring.can_fit(needs.data, empty) and
                self.cmd_ring.can_fit(needs.cmd, empty) and
                self.hit_ring.can_fit(needs.hit, empty) and
                self.stop_ring.can_fit(needs.stop, empty) and
                self.probe_ring.can_fit(needs.probe, empty) and
                self.state_ring.can_fit(needs.state, empty) and
                self.text_ring.can_fit(needs.text, empty))
            {
                break;
            }
            if (empty) return null;
            self.evict_oldest();
        }
        const empty = self.fifo_len == 0;
        return .{
            .data = self.data_ring.alloc_checked(needs.data, empty),
            .cmd = self.cmd_ring.alloc_checked(needs.cmd, empty),
            .hit = self.hit_ring.alloc_checked(needs.hit, empty),
            .stop = self.stop_ring.alloc_checked(needs.stop, empty),
            .probe = self.probe_ring.alloc_checked(needs.probe, empty),
            .state = self.state_ring.alloc_checked(needs.state, empty),
            .text = self.text_ring.alloc_checked(needs.text, empty),
        };
    }

    /// Forces the next lookup for `id` to miss (without mutating FIFO/rings mid-frame)
    /// and aborts any pending in-frame record for `id`.
    pub fn invalidate(self: *Store, id: Id) void {
        if (id == .none) return;
        if (self.lookup_slot(id)) |slot| {
            self.entries[slot].bypass_next = true;
        }
        for (self.records[0..self.records_len]) |*rec| {
            if (rec.id == id) rec.aborted = true;
        }
    }

    fn invalidate_entry(self: *Store, slot: u16, bypass_next: bool) void {
        const e = &self.entries[slot];
        if (e.valid) {
            self.index_remove(e.id);
            e.valid = false;
            self.live_count -= 1;
        }
        e.bypass_next = bypass_next;
        while (self.fifo_len > 0 and !self.entries[self.fifo[self.fifo_head]].valid) {
            self.evict_oldest();
        }
    }

    fn entry_contains_id(self: *const Store, e: *const SubtreeEntry, id: Id) bool {
        if (id == .none) return false;
        if (id == e.id) return true;
        const bits = bloom_bits(id);
        if ((e.interactive_bloom & bits) != bits) return false;
        for (self.data_pool[e.data_span.start..][0..e.data_span.len]) |d| {
            if (d.id == id) return true;
        }
        for (self.stop_pool[e.stop_span.start..][0..e.stop_span.len]) |s| {
            if (s.id == id) return true;
        }
        return false;
    }

    fn compute_scope_hash(ctx: *const Context) u64 {
        var h = std.hash.Wyhash.init(0x5449_5441_4e53_4350);
        h.update(std.mem.asBytes(&ctx.layer));
        h.update(std.mem.asBytes(&ctx.tabs.depth));
        h.update(std.mem.sliceAsBytes(ctx.tabs.path[0..ctx.tabs.depth]));
        h.update(std.mem.sliceAsBytes(ctx.tabs.traps[0..ctx.tabs.depth]));
        h.update(std.mem.sliceAsBytes(ctx.scope.items));
        const seed = ctx.id_seed();
        h.update(std.mem.asBytes(&seed));
        return h.final();
    }

    fn compute_style_hash(ctx: *const Context) u64 {
        var h = std.hash.Wyhash.init(0x5449_5441_4e53_5459);
        const density = if (ctx.metrics.density > 0) ctx.metrics.density else 1.0;
        const density_bits: u32 = @bitCast(density);
        const line_bits: u32 = @bitCast(ctx.metrics.line);
        h.update(std.mem.asBytes(&density_bits));
        h.update(std.mem.asBytes(&line_bits));
        h.update(std.mem.asBytes(&ctx.metrics.unit));
        h.update(std.mem.asBytes(&ctx.reduce_motion));
        h.update(std.mem.asBytes(&ctx.shadows));
        h.update(std.mem.asBytes(&ctx.support_hover));
        h.update(std.mem.asBytes(&ctx.window_focused));
        h.update(std.mem.asBytes(&ctx.style_scope_hash));
        return h.final();
    }

    fn synthesize_stamp(
        self: *const Store,
        ctx: *const Context,
        e: *const SubtreeEntry,
    ) ?InteractiveStamp {
        // Active pointer capture inside subtree forces bypass.
        if (ctx.capture != .none and self.entry_contains_id(e, ctx.capture)) return null;
        if (ctx.composition_len > 0) return null;

        const focused_inside: Id = if (ctx.focus != .none and self.entry_contains_id(e, ctx.focus))
            ctx.focus
        else
            .none;
        const focus_ring = focused_inside != .none and ctx.tabs.visible;

        // If any frame event targets this box or keyboard focus lives inside, bypass/miss so
        // interaction handlers inside `body` run identically to an uncached frame.
        if (focused_inside != .none and ctx.events.items.len > 0) return null;
        const near = hit_area.near(ctx.metrics.unit, e.recorded_box);
        for (ctx.events.items) |ev| {
            switch (ev.data) {
                .mouse => |m| if (point_in_rect(m.position, near)) return null,
                .wheel => |w| if (point_in_rect(w.position, near)) return null,
                .pinch => |p| if (point_in_rect(p.position, near)) return null,
                .drop => return null,
                .motion => |m| if (e.has_probes and point_in_rect(m.position, near))
                    return null,
                else => {},
            }
        }

        const ptr_in = e.has_probes and point_in_rect(ctx.pointer_position, near);
        if (ptr_in and e.has_probes) {
            return .{
                .focused_inside = focused_inside,
                .focus_ring = focus_ring,
                .pointer_in_box = true,
                .pointer_down = ctx.pointer_down,
                .pointer_x_bits = canonical_f32_bits(ctx.pointer_position.x),
                .pointer_y_bits = canonical_f32_bits(ctx.pointer_position.y),
            };
        }
        return .{
            .focused_inside = focused_inside,
            .focus_ring = focus_ring,
            .pointer_in_box = false,
            .pointer_down = false,
            .pointer_x_bits = 0,
            .pointer_y_bits = 0,
        };
    }

    fn states_unchanged(self: *const Store, ctx: *const Context, e: *const SubtreeEntry) bool {
        for (self.state_pool[e.state_span.start..][0..e.state_span.len]) |st| {
            const now = ctx.store.value_hash(st.key) orelse return false;
            if (now != st.value_hash) return false;
        }
        return true;
    }

    fn touch_states(self: *const Store, ctx: *Context, e: *const SubtreeEntry) void {
        for (self.state_pool[e.state_span.start..][0..e.state_span.len]) |st| {
            _ = ctx.store.touch(st.key);
        }
    }

    /// Attempts a cache hit; returns `true` if replayed (caller skips `body`), or `false` if
    /// caller must execute `body` (with recording started when cacheable).
    pub fn try_begin(
        self: *Store,
        ctx: *Context,
        key: CachedKey,
        out_record_idx: *?u16,
    ) context.Error!bool {
        out_record_idx.* = null;
        if (self.bypass or key.id == .none) {
            self.stats.bypasses += 1;
            self.stats.frame_bypasses += 1;
            return false;
        }
        // Nested cached inside a currently-recording outer cached runs live inside the outer body.
        if (self.record_depth > 0) {
            self.stats.bypasses += 1;
            self.stats.frame_bypasses += 1;
            return false;
        }

        const scope_hash = compute_scope_hash(ctx);
        const style_hash = compute_style_hash(ctx);

        if (self.lookup_slot(key.id)) |slot| {
            const e = &self.entries[slot];
            if (e.valid and !e.bypass_next and
                e.version == key.version and
                e.constraints.eql(key.constraints) and
                e.scope_hash == scope_hash and
                e.style_hash == style_hash and
                self.replays_len < ACTIVE_REPLAYS_MAX and
                e.last_frame_used != ctx.frame_index + 1)
            {
                if (self.synthesize_stamp(ctx, e)) |stamp| {
                    if (stamp.eql(e.recorded_stamp) and self.states_unchanged(ctx, e)) {
                        if (try self.replay_entry(ctx, slot)) {
                            e.last_frame_used = ctx.frame_index + 1;
                            self.stats.hits += 1;
                            self.stats.frame_hits += 1;
                            return true;
                        }
                    }
                }
            }
            if (e.bypass_next) e.bypass_next = false;
        }

        // Miss: begin recording if capacity permits.
        self.stats.misses += 1;
        self.stats.frame_misses += 1;
        if (self.records_len >= ACTIVE_RECORDS_MAX or self.record_depth >= NEST_MAX) {
            self.stats.bypasses += 1;
            self.stats.frame_bypasses += 1;
            return false;
        }
        const rec_idx = self.records_len;
        self.records_len += 1;
        self.records[rec_idx] = .{
            .id = key.id,
            .version = key.version,
            .constraints = key.constraints,
            .scope_hash = scope_hash,
            .style_hash = style_hash,
            .start = FrameCursors.capture(ctx),
            .state_start = self.pending_states_len,
            .state_count = 0,
            .recorded_pointer_pos = ctx.pointer_position,
            .recorded_pointer_down = ctx.pointer_down,
        };
        self.record_stack[self.record_depth] = rec_idx;
        self.record_depth += 1;
        out_record_idx.* = rec_idx;
        return false;
    }

    pub fn end_record(self: *Store, ctx: *Context, rec_idx: u16) void {
        assert(self.record_depth > 0);
        assert(self.record_stack[self.record_depth - 1] == rec_idx);
        self.record_depth -= 1;

        const rec = &self.records[rec_idx];
        rec.end = FrameCursors.capture(ctx);

        // Automatic bypass conditions (docs/design/levi.md §5.3).
        if (rec.aborted or
            rec.end.layers != rec.start.layers or
            rec.end.floats != rec.start.floats or
            rec.end.scrolls != rec.start.scrolls or
            rec.end.scroll_viewports != rec.start.scroll_viewports or
            rec.end.drags != rec.start.drags or
            rec.end.shapes != rec.start.shapes or
            rec.end.caret_owner != rec.start.caret_owner or
            rec.end.has_caret != rec.start.has_caret or
            rec.end.refresh_present != rec.start.refresh_present or
            rec.end.wake_at_ms != rec.start.wake_at_ms or
            rec.end.anim_signals != rec.start.anim_signals or
            rec.end.tooltip_present != rec.start.tooltip_present or
            rec.end.redo != rec.start.redo or
            rec.end.motion_scope != rec.start.motion_scope or
            ctx.composition_len > 0 or
            ctx.layout_error_count > 0)
        {
            rec.aborted = true;
            self.stats.bypasses += 1;
            self.stats.frame_bypasses += 1;
            return;
        }

        // Check whether any accessed state slot mutated during `body`.
        for (self.pending_states[rec.state_start..][0..rec.state_count]) |st| {
            const after = ctx.store.value_hash(st.key);
            if (after == null or st.hash_before == null or after.? != st.hash_before.?) {
                rec.aborted = true;
                self.stats.bypasses += 1;
                self.stats.frame_bypasses += 1;
                return;
            }
        }

        // Identify top-level nodes added to the enclosing parent container during `body`.
        const added_slots = rec.end.slot_stack -| rec.start.slot_stack;
        if (added_slots == 0 or added_slots > TOP_CHILDREN_MAX) {
            rec.aborted = true;
            self.stats.bypasses += 1;
            self.stats.frame_bypasses += 1;
            return;
        }
        const parent_node = ctx.levi_frame.current_open_node();
        var top_n: u8 = 0;
        var ni: u32 = rec.start.nodes;
        while (ni < rec.end.nodes) : (ni += 1) {
            if (ctx.levi_frame.node_parent(ni) == parent_node) {
                if (top_n >= TOP_CHILDREN_MAX) {
                    rec.aborted = true;
                    return;
                }
                rec.top_nodes[top_n] = ni;
                top_n += 1;
            }
        }
        if (top_n == 0 or top_n != added_slots) {
            rec.aborted = true;
            self.stats.bypasses += 1;
            self.stats.frame_bypasses += 1;
            return;
        }
        rec.top_count = top_n;
        rec.first_node = rec.top_nodes[0];
        rec.last_node = rec.top_nodes[top_n - 1];
        ctx.levi_frame.mark_record_hook(rec.first_node);
        ctx.levi_frame.mark_record_hook(rec.last_node);
    }

    fn replay_entry(self: *Store, ctx: *Context, slot: u16) context.Error!bool {
        const e = &self.entries[slot];
        const n_data = e.data_span.len;
        const n_stops = e.stop_span.len;
        const n_text = e.text_span.len;
        const n_probes = e.probe_span.len;

        if (ctx.data.items.len + n_data > ctx.options.elements_max or
            ctx.ids.count() + n_data > ctx.options.elements_max or
            ctx.tabs.stops.items.len + n_stops > ctx.tabs.stops.capacity or
            ctx.text.items.len + n_text > ctx.options.text_bytes_max or
            ctx.probes.items.len + n_probes > ctx.probes.capacity)
        {
            return false;
        }

        // Verify none of the replayed IDs already exist in this frame.
        for (self.data_pool[e.data_span.start..][0..n_data]) |d| {
            if (d.id != .none and ctx.ids.contains(d.id)) return false;
        }

        const first_data: u32 = @intCast(ctx.data.items.len);
        const first_text: u32 = @intCast(ctx.text.items.len);
        const first_probe: u32 = @intCast(ctx.probes.items.len);

        if (n_text > 0) {
            _ = try ctx.add_text(self.text_pool[e.text_span.start..][0..n_text]);
        }

        const data_slice = self.data_pool[e.data_span.start..][0..n_data];
        const decl_slice = self.decl_pool[e.data_span.start..][0..n_data];
        for (data_slice, decl_slice) |local, decl| {
            const shifted = shift_data(local, 0, first_text);
            ctx.data.appendAssumeCapacity(shifted);
            if (shifted.id != .none) {
                var d = decl;
                d.layout_id = NONE_U32;
                ctx.ids.putAssumeCapacityNoClobber(shifted.id, d);
                if (shifted.tag.len != 0) {
                    if (ctx.tags.items.len == ctx.tags.capacity) return error.ElementsFull;
                    ctx.record_tag(shifted.id, shifted.tag);
                }
            }
        }

        if (n_stops > 0) {
            ctx.tabs.stops.appendSliceAssumeCapacity(
                self.stop_pool[e.stop_span.start..][0..n_stops],
            );
        }

        if (n_probes > 0) {
            // Replay probes shifted to the entry's last-frame origin so `settle_probes` and
            // `export_motion_filter` match an uncached frame on both idle and scroll frames.
            const prev_dx = e.last_origin[0] - e.recorded_origin[0];
            const prev_dy = e.last_origin[1] - e.recorded_origin[1];
            for (self.probe_pool[e.probe_span.start..][0..n_probes]) |p| {
                ctx.probes.appendAssumeCapacity(shift_probe(p, prev_dx, prev_dy));
            }
        }

        // Touch all retained state slots owned by this cached subtree.
        self.touch_states(ctx, e);

        const replay_idx = self.replays_len;
        self.replays_len += 1;
        var rep: ActiveReplay = .{
            .entry_slot = slot,
            .first_data = first_data,
            .first_text = first_text,
            .first_probe = first_probe,
            .probe_count = n_probes,
            .top_count = e.top_count,
        };

        // Emit pinned Levi proxy leaf slot(s). For single-root subtrees (the common case),
        // this emits exactly ONE pinned Levi proxy leaf!
        for (0..e.top_count) |ti| {
            const tc = e.top_children[ti];
            const marker_id = id_file.make(e.id, @src(), .{ .number = ti });
            const emit_idx: u16 = if (ti == 0) replay_idx else NONE_U16;
            const node_idx = ctx.levi_frame.open_subtree_marker(
                ctx,
                marker_id,
                emit_idx,
                tc.width,
                tc.height,
                if (tc.has_margin) tc.margin else null,
            );
            rep.top_nodes[ti] = node_idx;
            if (ti == 0) rep.marker_node = node_idx;
        }
        self.replays[replay_idx] = rep;
        return true;
    }

    /// Expands recorded commands for a replayed subtree marker during `LeviFrame.emit_subtree`.
    pub fn emit_replay(
        self: *Store,
        ctx: *Context,
        replay_idx: u16,
        enclosing_clip: Rect,
    ) context.Error!void {
        if (replay_idx >= self.replays_len) return;
        const rep = &self.replays[replay_idx];
        const e = &self.entries[rep.entry_slot];
        const new_box = ctx.levi_frame.node_rect(rep.marker_node);
        const scale = if (ctx.metrics.density > 0) ctx.metrics.density else 1.0;

        // Verify pinned proxy size(s) and sub-pixel origin phase (docs/design/levi.md §5.3).
        var geom_ok = true;
        for (0..rep.top_count) |ti| {
            const tc = e.top_children[ti];
            const nb = ctx.levi_frame.node_rect(rep.top_nodes[ti]);
            if (nb.width != tc.width or nb.height != tc.height) {
                geom_ok = false;
                break;
            }
            if (ti > 0) {
                const rel_x = nb.x - new_box.x;
                const rel_y = nb.y - new_box.y;
                if (rel_x != tc.rel_x or rel_y != tc.rel_y) {
                    geom_ok = false;
                    break;
                }
            }
        }

        const dx = new_box.x - e.recorded_origin[0];
        const dy = new_box.y - e.recorded_origin[1];
        const new_phase = origin_phase(new_box.x, new_box.y, scale);
        const phase_ok =
            canonical_f32_bits(new_phase[0]) == canonical_f32_bits(e.recorded_origin_phase[0]) and
            canonical_f32_bits(new_phase[1]) == canonical_f32_bits(e.recorded_origin_phase[1]);
        const snap_ok = !e.has_snap_fill or (@round(dx) == dx and @round(dy) == dy);

        const shifted_bounds = moved(e.rel_bounds, new_box.x, new_box.y);
        const clip_ok = if (e.has_inner_scissor or e.has_paint_inset)
            rect_contains(enclosing_clip, shifted_bounds)
        else
            true;

        // If pointer moved under a newly scrolled box, invalidate & redo cleanly.
        const scrolled_under_pointer = e.has_probes and (dx != 0 or dy != 0) and
            point_in_rect(ctx.pointer_position, hit_area.near(ctx.metrics.unit, shifted_bounds));

        if (!geom_ok or !phase_ok or !snap_ok or !clip_ok or scrolled_under_pointer) {
            rep.mismatched = true;
            e.bypass_next = true;
            ctx.redo_frame(@src());
            return;
        }

        const n_cmds = e.cmd_span.len;
        if (ctx.commands.items.len + n_cmds > ctx.options.commands_max) {
            return error.CommandsFull;
        }
        const cull = !rect_contains(enclosing_clip, shifted_bounds);
        for (self.cmd_pool[e.cmd_span.start..][0..n_cmds]) |item| {
            var shifted = shift_command(item, rep.first_data, rep.first_text, new_box.x, new_box.y);
            if (shifted.kind == .scissor_start) {
                shifted.box = intersect_rect(shifted.box, enclosing_clip);
            } else if (cull and switch (shifted.kind) {
                .scissor_end, .overlay_start, .overlay_end => false,
                else => true,
            }) {
                if (!rects_overlap(shifted.box, enclosing_clip)) continue;
            }
            ctx.commands.appendAssumeCapacity(shifted);
        }

        for (self.hit_pool[e.hit_span.start..][0..e.hit_span.len]) |hit| {
            ctx.subtrees.boxes.putAssumeCapacity(hit.id, moved(hit.rel_box, new_box.x, new_box.y));
        }

        e.last_origin = .{ new_box.x, new_box.y };
        e.recorded_box = shifted_bounds;
    }

    /// Commits all completed Miss recordings into the bounded replay arena after `emit_commands`.
    pub fn finish_frame(self: *Store, ctx: *Context) void {
        if (self.bypass) {
            self.records_len = 0;
            self.replays_len = 0;
            return;
        }

        // Evict any replayed entries that hit a post-solve mismatch so the redo pass rebuilds them.
        for (self.replays[0..self.replays_len]) |rep| {
            if (rep.mismatched) {
                self.invalidate_entry(rep.entry_slot, true);
            }
        }

        const scale = if (ctx.metrics.density > 0) ctx.metrics.density else 1.0;

        for (self.records[0..self.records_len]) |*rec| {
            if (rec.aborted) continue;
            if (rec.cmd_start == NONE_U32 or rec.cmd_end == NONE_U32 or
                rec.cmd_end < rec.cmd_start)
            {
                continue;
            }
            self.commit_record(ctx, rec, scale);
        }

        self.records_len = 0;
        self.replays_len = 0;
        self.pending_states_len = 0;
    }

    fn commit_record(self: *Store, ctx: *const Context, rec: *const ActiveRecord, scale: f32) void {
        const n_data = rec.end.data - rec.start.data;
        const n_stops = rec.end.stops - rec.start.stops;
        const n_text = rec.end.text - rec.start.text;
        const n_probes = rec.end.probes - rec.start.probes;
        const n_cmds = rec.cmd_end - rec.cmd_start;
        const n_states: u32 = rec.state_count;
        // Skip caching on a subtree's first mount before `previous_ids` holds its children,
        // so `target_of` hover probes inside `body` are fully populated before recording.
        for (ctx.data.items[rec.start.data..rec.end.data]) |d| {
            if (d.id != .none and !ctx.previous_ids.contains(d.id)) return;
        }

        // Compute bounds & count hits before allocating ring space; skip partially clipped
        // subtrees so every cached entry holds its complete unclipped command stream.
        const first_rect = ctx.levi_frame.node_rect(rec.first_node);
        const origin_x = first_rect.x;
        const origin_y = first_rect.y;
        var bounds = first_rect;
        var top_children: [TOP_CHILDREN_MAX]TopChild = undefined;
        for (0..rec.top_count) |ti| {
            const ni = rec.top_nodes[ti];
            const nr = ctx.levi_frame.node_rect(ni);
            bounds = union_rect(bounds, nr);
            top_children[ti] = .{
                .width = nr.width,
                .height = nr.height,
                .rel_x = nr.x - origin_x,
                .rel_y = nr.y - origin_y,
            };
        }
        var n_hits: u32 = 0;
        for (ctx.data.items[rec.start.data..rec.end.data]) |d| {
            if (d.id != .none) {
                if (ctx.box_of(d.id)) |b| {
                    bounds = union_rect(bounds, b);
                    n_hits += 1;
                }
            }
        }
        if (rec.has_clip and !rect_contains(rec.enclosing_clip, bounds)) return;
        if (n_data > self.data_ring.cap / 2 or
            n_cmds > self.cmd_ring.cap / 2 or
            n_hits > self.hit_ring.cap / 2 or
            n_stops > self.stop_ring.cap / 2 or
            n_probes > self.probe_ring.cap / 2 or
            n_states > self.state_ring.cap / 2 or
            n_text > self.text_ring.cap / 2)
        {
            self.stats.bypasses += 1;
            self.stats.frame_bypasses += 1;
            return;
        }

        // Invalidate any stale entry for the same id before allocating a fresh FIFO slot.
        if (self.lookup_slot(rec.id)) |old_slot| {
            self.invalidate_entry(old_slot, false);
        }
        // Reserve a slot and space in all 7 ring pools atomically (evicting oldest entries first).
        const starts = self.reserve_rings(.{
            .data = n_data,
            .cmd = n_cmds,
            .hit = n_hits,
            .stop = n_stops,
            .probe = n_probes,
            .state = n_states,
            .text = n_text,
        }) orelse return;
        const data_start = starts.data;
        const cmd_start = starts.cmd;
        const hit_start = starts.hit;
        const stop_start = starts.stop;
        const probe_start = starts.probe;
        const state_start = starts.state;
        const text_start = starts.text;

        self.free_len -= 1;
        const slot = self.free_slots[self.free_len];

        // Copy text bytes.
        if (n_text > 0) {
            @memcpy(
                self.text_pool[text_start..][0..n_text],
                ctx.text.items[rec.start.text..rec.end.text],
            );
        }

        // Copy declarations, UserData, hits, and build interactive bloom filter.
        var bloom: u64 = bloom_bits(rec.id);
        var hit_i: u32 = 0;
        var has_snap_fill = false;
        var has_paint_inset = false;
        for (ctx.data.items[rec.start.data..rec.end.data], 0..) |d, i| {
            if (d.snap_fill_origin) has_snap_fill = true;
            if (d.paint_inset_y != 0) has_paint_inset = true;
            self.data_pool[data_start + i] = shift_data(d, rec.start.text, 0);
            if (d.id != .none) {
                bloom |= bloom_bits(d.id);
                const decl = ctx.ids.get(d.id) orelse context.Declaration{
                    .source = @src(),
                    .parent = d.parent,
                    .layout_id = NONE_U32,
                    .layer = ctx.layer,
                };
                self.decl_pool[data_start + i] = decl;
                if (ctx.box_of(d.id)) |b| {
                    bounds = union_rect(bounds, b);
                    self.hit_pool[hit_start + hit_i] = .{
                        .id = d.id,
                        .rel_box = moved(b, -origin_x, -origin_y),
                    };
                    hit_i += 1;
                }
            } else {
                self.decl_pool[data_start + i] = .{
                    .source = @src(),
                    .parent = .none,
                    .layout_id = NONE_U32,
                    .layer = ctx.layer,
                };
            }
        }

        // Copy tab stops.
        if (n_stops > 0) {
            const stops = ctx.tabs.stops.items[rec.start.stops..rec.end.stops];
            @memcpy(self.stop_pool[stop_start..][0..n_stops], stops);
            for (stops) |s| bloom |= bloom_bits(s.id);
        }

        // Copy probes (stored at `origin`, shifted by `last_origin - recorded_origin` on replay).
        if (n_probes > 0) {
            const probes = ctx.probes.items[rec.start.probes..rec.end.probes];
            @memcpy(self.probe_pool[probe_start..][0..n_probes], probes);
            for (probes) |p| switch (p) {
                .target => |t| bloom |= bloom_bits(t.id),
                else => {},
            };
        }

        // Copy accessed state keys with their verified hashes.
        if (n_states > 0) {
            for (self.pending_states[rec.state_start..][0..rec.state_count], 0..) |st, i| {
                self.state_pool[state_start + i] = .{
                    .key = st.key,
                    .value_hash = st.hash_before.?,
                };
            }
        }

        // Copy commands relative to `(origin_x, origin_y)`, `rec.start.data`, and `rec.start.text`.
        var has_inner_scissor = false;
        for (ctx.commands.items[rec.cmd_start..rec.cmd_end], 0..) |c, i| {
            if (c.kind == .scissor_start) has_inner_scissor = true;
            self.cmd_pool[cmd_start + i] = normalize_command(
                c,
                rec.start.data,
                rec.start.text,
                origin_x,
                origin_y,
            );
        }

        const clip_rel: Rect = if (rec.has_clip) .{
            .x = rec.enclosing_clip.x - origin_x,
            .y = rec.enclosing_clip.y - origin_y,
            .width = rec.enclosing_clip.width,
            .height = rec.enclosing_clip.height,
        } else .{};

        const has_probes = n_probes > 0;
        const focused_inside: Id = blk: {
            if (ctx.focus == .none) break :blk .none;
            if (ctx.focus == rec.id) break :blk ctx.focus;
            for (self.data_pool[data_start..][0..n_data]) |d| {
                if (d.id == ctx.focus) break :blk ctx.focus;
            }
            for (self.stop_pool[stop_start..][0..n_stops]) |s| {
                if (s.id == ctx.focus) break :blk ctx.focus;
            }
            break :blk .none;
        };
        const ptr_in = has_probes and point_in_rect(rec.recorded_pointer_pos, bounds);
        const stamp: InteractiveStamp = .{
            .focused_inside = focused_inside,
            .focus_ring = focused_inside != .none and ctx.tabs.visible,
            .pointer_in_box = ptr_in,
            .pointer_down = if (ptr_in) rec.recorded_pointer_down else false,
            .pointer_x_bits = if (ptr_in) canonical_f32_bits(rec.recorded_pointer_pos.x) else 0,
            .pointer_y_bits = if (ptr_in) canonical_f32_bits(rec.recorded_pointer_pos.y) else 0,
        };

        self.entries[slot] = .{
            .id = rec.id,
            .version = rec.version,
            .constraints = rec.constraints,
            .scope_hash = rec.scope_hash,
            .style_hash = rec.style_hash,
            .interactive_bloom = bloom,
            .recorded_stamp = stamp,
            .recorded_origin = .{ origin_x, origin_y },
            .last_origin = .{ origin_x, origin_y },
            .recorded_origin_phase = origin_phase(origin_x, origin_y, scale),
            .recorded_box = bounds,
            .rel_bounds = moved(bounds, -origin_x, -origin_y),
            .recorded_clip_rel = clip_rel,
            .was_clipped = false,
            .has_inner_scissor = has_inner_scissor,
            .has_paint_inset = has_paint_inset,
            .has_probes = has_probes,
            .has_snap_fill = has_snap_fill,
            .top_count = rec.top_count,
            .top_children = top_children,
            .data_span = .{ .start = data_start, .len = n_data },
            .cmd_span = .{ .start = cmd_start, .len = n_cmds },
            .hit_span = .{ .start = hit_start, .len = hit_i },
            .stop_span = .{ .start = stop_start, .len = n_stops },
            .probe_span = .{ .start = probe_start, .len = n_probes },
            .state_span = .{ .start = state_start, .len = n_states },
            .text_span = .{ .start = text_start, .len = n_text },
            .in_use = true,
            .valid = true,
            .bypass_next = false,
            .last_frame_used = ctx.frame_index,
        };

        self.index_insert(rec.id, slot);
        self.fifo[self.fifo_tail] = slot;
        self.fifo_tail = @intCast((self.fifo_tail + 1) % self.fifo.len);
        self.fifo_len += 1;
        self.live_count += 1;
    }
};

// --- Geometry & Span helpers ---

inline fn canonical_f32_bits(v: f32) u32 {
    if (v == 0.0) return 0;
    return @bitCast(v);
}

inline fn origin_phase(x: f32, y: f32, scale: f32) [2]f32 {
    const sx = x * scale;
    const sy = y * scale;
    return .{ sx - @floor(sx), sy - @floor(sy) };
}

inline fn moved(box: Rect, dx: f32, dy: f32) Rect {
    return .{ .x = box.x + dx, .y = box.y + dy, .width = box.width, .height = box.height };
}

inline fn point_in_rect(p: Point, r: Rect) bool {
    return p.x >= r.x and p.x < r.x + r.width and p.y >= r.y and p.y < r.y + r.height;
}

inline fn rect_contains(outer: Rect, inner: Rect) bool {
    if (inner.width <= 0 or inner.height <= 0) return true;
    return inner.x >= outer.x and inner.y >= outer.y and
        inner.x + inner.width <= outer.x + outer.width and
        inner.y + inner.height <= outer.y + outer.height;
}
inline fn rects_overlap(a: Rect, b: Rect) bool {
    return a.x < b.x + b.width and a.x + a.width > b.x and
        a.y < b.y + b.height and a.y + a.height > b.y;
}

inline fn union_rect(a: Rect, b: Rect) Rect {
    if (a.width <= 0 and a.height <= 0) return b;
    if (b.width <= 0 and b.height <= 0) return a;
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.width, b.x + b.width);
    const y1 = @max(a.y + a.height, b.y + b.height);
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

inline fn intersect_rect(a: Rect, b: Rect) Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.width, b.x + b.width);
    const y1 = @min(a.y + a.height, b.y + b.height);
    return .{ .x = x0, .y = y0, .width = @max(0, x1 - x0), .height = @max(0, y1 - y0) };
}

fn shift_span(span: Span, from: u32, to: u32) Span {
    if (span.len == 0) return .empty;
    return .{ .start = span.start - from + to, .len = span.len };
}

fn shift_data(data: command.UserData, from: u32, to: u32) command.UserData {
    var out = data;
    inline for (.{ "contents", "label", "value", "link", "marks", "tag" }) |field| {
        @field(out, field) = shift_span(@field(data, field), from, to);
    }
    return out;
}

fn shift_probe(probe: context.Probe, dx: f32, dy: f32) context.Probe {
    if (dx == 0 and dy == 0) return probe;
    return switch (probe) {
        .target => |t| .{ .target = .{
            .id = t.id,
            .box = moved(t.box, dx, dy),
            .clip = t.clip,
            .layer = t.layer,
            .grow = t.grow,
        } },
        .box => |b| .{ .box = moved(b, dx, dy) },
        .track => |b| .{ .track = moved(b, dx, dy) },
    };
}

fn normalize_command(
    item: command.Command,
    base_data: u32,
    base_text: u32,
    origin_x: f32,
    origin_y: f32,
) command.Command {
    var out = item;
    if (item.data != .none) {
        const idx = @backingInt(item.data);
        if (idx >= base_data) {
            out.data = @fromBackingInt(idx - base_data);
        }
    }
    if (item.kind == .text) {
        out.kind.text.text = shift_span(item.kind.text.text, base_text, 0);
    } else if (item.kind == .custom and item.kind.custom == .shimmer) {
        out.kind.custom.shimmer.text = shift_span(item.kind.custom.shimmer.text, base_text, 0);
    }
    switch (item.kind) {
        .scissor_end, .overlay_end => {},
        else => out.box = moved(item.box, -origin_x, -origin_y),
    }
    return out;
}

fn shift_command(
    item: command.Command,
    base_data: u32,
    base_text: u32,
    origin_x: f32,
    origin_y: f32,
) command.Command {
    var out = item;
    if (item.data != .none) {
        out.data = @fromBackingInt(@backingInt(item.data) + base_data);
    }
    if (item.kind == .text) {
        out.kind.text.text = shift_span(item.kind.text.text, 0, base_text);
    } else if (item.kind == .custom and item.kind.custom == .shimmer) {
        out.kind.custom.shimmer.text = shift_span(item.kind.custom.shimmer.text, 0, base_text);
    }
    switch (item.kind) {
        .scissor_end, .overlay_end => {},
        else => out.box = moved(item.box, origin_x, origin_y),
    }
    return out;
}

/// Executes `body(ctx, args)` behind Layer 3 subtree caching.
/// On hit: skips `body`, emits pinned Levi proxy leaf(s), and replays commands/hits/focus/a11y.
/// On miss or bypass: runs `body` and records into the bounded replay arena.
pub fn cached(
    ctx: *Context,
    key: CachedKey,
    comptime body: anytype,
    args: anytype,
) CachedReturnError(@TypeOf(body))!void {
    var rec_idx: ?u16 = null;
    if (try ctx.subtrees.try_begin(ctx, key, &rec_idx)) {
        return;
    }
    if (rec_idx) |ri| {
        errdefer ctx.subtrees.records[ri].aborted = true;
        defer ctx.subtrees.end_record(ctx, ri);
        try @call(.auto, body, .{ctx} ++ args);
    } else {
        try @call(.auto, body, .{ctx} ++ args);
    }
}

pub fn CachedReturnError(comptime BodyFn: type) type {
    const info = @typeInfo(BodyFn);
    const ret = info.@"fn".return_type orelse return context.Error;
    return switch (@typeInfo(ret)) {
        .error_union => |eu| eu.error_set || context.Error,
        else => context.Error,
    };
}

fn test_push_ring_entry(store: *Store, id: Id, needs: RingNeeds) !RingStarts {
    const starts = store.reserve_rings(needs) orelse return error.OutOfSpace;
    store.free_len -= 1;
    const slot = store.free_slots[store.free_len];
    store.entries[slot] = .{
        .id = id,
        .data_span = .{ .start = starts.data, .len = needs.data },
        .cmd_span = .{ .start = starts.cmd, .len = needs.cmd },
        .hit_span = .{ .start = starts.hit, .len = needs.hit },
        .stop_span = .{ .start = starts.stop, .len = needs.stop },
        .probe_span = .{ .start = starts.probe, .len = needs.probe },
        .state_span = .{ .start = starts.state, .len = needs.state },
        .text_span = .{ .start = starts.text, .len = needs.text },
        .in_use = true,
        .valid = true,
    };
    store.index_insert(id, slot);
    store.fifo[store.fifo_tail] = slot;
    store.fifo_tail = @intCast((store.fifo_tail + 1) % store.fifo.len);
    store.fifo_len += 1;
    store.live_count += 1;
    return starts;
}

fn test_expect_disjoint_rings(store: *const Store) !void {
    const testing = std.testing;
    const rings = .{
        .{ "data_span", store.data_ring },
        .{ "cmd_span", store.cmd_ring },
        .{ "hit_span", store.hit_ring },
        .{ "stop_span", store.stop_ring },
        .{ "probe_span", store.probe_ring },
        .{ "state_span", store.state_ring },
        .{ "text_span", store.text_ring },
    };
    inline for (rings) |pair| {
        const field = pair[0];
        const ring = pair[1];
        if (store.fifo_len == 0) {
            try testing.expectEqual(@as(u32, 0), ring.head);
            try testing.expectEqual(@as(u32, 0), ring.tail);
        } else {
            const oldest = &store.entries[store.fifo[store.fifo_head]];
            try testing.expectEqual(@field(oldest, field).start, ring.head);
        }
        var a: u32 = 0;
        while (a < store.fifo_len) : (a += 1) {
            const slot_a = store.fifo[(store.fifo_head + a) % store.fifo.len];
            const sa = @field(store.entries[slot_a], field);
            if (sa.len == 0) continue;
            try testing.expect(sa.start + sa.len <= ring.cap);
            var b: u32 = a + 1;
            while (b < store.fifo_len) : (b += 1) {
                const slot_b = store.fifo[(store.fifo_head + b) % store.fifo.len];
                const sb = @field(store.entries[slot_b], field);
                if (sb.len == 0) continue;
                const overlap = sa.start < sb.start + sb.len and sb.start < sa.start + sa.len;
                try testing.expect(!overlap);
            }
        }
    }
}

test "subtree_cache: ring wrap keeps tail strictly below head and never overwrites live spans" {
    const testing = std.testing;
    var store = try Store.init(testing.allocator, 64);
    defer store.deinit(testing.allocator);

    // Shrink data_ring cap to exercise exact wrap boundaries quickly.
    store.data_ring.cap = 100;
    const id1 = id_file.make(.none, @src(), .{ .number = 1 });
    const id2 = id_file.make(.none, @src(), .{ .number = 2 });
    const id3 = id_file.make(.none, @src(), .{ .number = 3 });
    const id4 = id_file.make(.none, @src(), .{ .number = 4 });
    const id5 = id_file.make(.none, @src(), .{ .number = 5 });

    // Fill [0..50) and [50..100).
    _ = try test_push_ring_entry(&store, id1, .{ .data = 50 });
    _ = try test_push_ring_entry(&store, id2, .{ .data = 50 });
    try test_expect_disjoint_rings(&store);

    // Wrap with need == 50 would hit head == 50 after evicting id1; strict `<` must also evict id2.
    const s3 = try test_push_ring_entry(&store, id3, .{ .data = 50 });
    try testing.expectEqual(@as(u32, 0), s3.data);
    try testing.expect(store.lookup_slot(id1) == null);
    try testing.expect(store.lookup_slot(id2) == null);
    try test_expect_disjoint_rings(&store);

    // Fill [0..30), [30..70), then wrap to [0..20) leaving head=30, tail=20.
    store.clear();
    store.data_ring.cap = 100;
    _ = try test_push_ring_entry(&store, id1, .{ .data = 30 });
    _ = try test_push_ring_entry(&store, id2, .{ .data = 40 });
    // Evicts id1 -> head=30; [0..40) fails (40 !< 30) -> evicts id2 -> [0..40).
    _ = try test_push_ring_entry(&store, id3, .{ .data = 40 });
    try test_expect_disjoint_rings(&store);

    // Create wrapped state: id1=[0..30), id2=[30..80), then id3 wraps to [0..25).
    store.clear();
    store.data_ring.cap = 100;
    _ = try test_push_ring_entry(&store, id1, .{ .data = 30 });
    _ = try test_push_ring_entry(&store, id2, .{ .data = 50 });
    // 80+25 > 100: evicts id1 -> head=30; 25 < 30 -> [0..25).
    const w3 = try test_push_ring_entry(&store, id3, .{ .data = 25 });
    try testing.expectEqual(@as(u32, 0), w3.data);
    try testing.expectEqual(@as(u32, 25), store.data_ring.tail);
    // Next alloc of 5 would make tail+need == head (30 == 30): must evict id2 instead of colliding!
    const w4 = try test_push_ring_entry(&store, id4, .{ .data = 5 });
    try testing.expect(store.lookup_slot(id2) == null);
    try testing.expectEqual(@as(u32, 25), w4.data);
    // Subsequent alloc must remain strictly disjoint from id3 [0..25) and id4 [25..30).
    _ = try test_push_ring_entry(&store, id5, .{ .data = 40 });
    try test_expect_disjoint_rings(&store);
}

test "subtree_cache: multi-ring eviction emptying FIFO never orphans earlier ring spans" {
    const testing = std.testing;
    var store = try Store.init(testing.allocator, 64);
    defer store.deinit(testing.allocator);

    store.data_ring.cap = 200;
    store.text_ring.cap = 100;
    const id1 = id_file.make(.none, @src(), .{ .number = 10 });
    const id2 = id_file.make(.none, @src(), .{ .number = 11 });
    const id3 = id_file.make(.none, @src(), .{ .number = 12 });

    // Entry 1 takes small data [0..20) and half text [0..50).
    _ = try test_push_ring_entry(&store, id1, .{ .data = 20, .text = 50 });
    // Entry 2 takes small data [20..40) and remaining text [50..100).
    _ = try test_push_ring_entry(&store, id2, .{ .data = 20, .text = 50 });
    try test_expect_disjoint_rings(&store);

    // Entry 3 fits data without eviction, while text=50 evicts both id1 and id2 (fifo_len -> 0).
    // Atomic reservation resets all rings before assigning data_start, keeping data_ring in sync.
    const s3 = try test_push_ring_entry(&store, id3, .{ .data = 20, .text = 50 });
    try testing.expectEqual(@as(u32, 0), s3.data);
    try testing.expectEqual(@as(u32, 0), s3.text);
    try testing.expectEqual(@as(u32, 0), store.data_ring.head);
    try testing.expectEqual(@as(u32, 20), store.data_ring.tail);
    try test_expect_disjoint_rings(&store);

    // Another commit must allocate after id3's data span [0..20), never overwriting it.
    const id4 = id_file.make(.none, @src(), .{ .number = 13 });
    const s4 = try test_push_ring_entry(&store, id4, .{ .data = 20, .text = 40 });
    try testing.expectEqual(@as(u32, 20), s4.data);
    try test_expect_disjoint_rings(&store);
}
