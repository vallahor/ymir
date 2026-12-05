//! A variable-height virtual list over `ui/ymui/measured_list.zig` and
//! `scroll.scroll_list_begin` (`.measured` mode). It measures heights through a bounded cache
//! per list and runs `build_row` only for the visible window `[first..end]`. The scroll position
//! is a row index, so a row above the first drawn row can change its height without moving the
//! rows on screen. Zero allocations per frame.
//! `MeasuredList.new(Ctx, name, &state, count, ctx, row_key, measure_row, build_row, .{})`.

const std = @import("std");
const context = @import("../context.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const measured_list = @import("../measured_list.zig");
const metrics = @import("../metrics.zig");
const scroll_file = @import("../scroll.zig");

const Context = context.Context;
const Element = elements.Element;
const Error = context.Error;
const Id = id_file.Id;
const ViewIndex = elements.ViewIndex;
const Window = elements.Window;

const MeasuredListSlot = struct {
    state_ref: ViewIndex,
    ctx_ref: ViewIndex,
    count: u32,
    options: Options,
};

pub const CACHE_CAPACITY: u32 = 256;
pub const VISIBLE_MAX: u32 = 128;

pub const State = struct {
    cache: measured_list.LayoutCache(CACHE_CAPACITY) = .{},
    heights: [VISIBLE_MAX]f32 = undefined,
    last_first: u32 = 0,
    last_end: u32 = 0,
};

pub const Options = struct {
    width: element.Sizing = .grow,
    height: ?f32 = null,
    gap: metrics.Space = .none,
    reveal: ?u32 = null,
    force_reveal: bool = false,
};

fn first_ending_at(
    cache: *measured_list.LayoutCache(CACHE_CAPACITY),
    model: *measured_list.Model,
    last: u32,
    width: f32,
    viewport_height: f32,
    gap: f32,
) u32 {
    var first = last;
    var sum: f64 = 0;
    var steps: u32 = 0;
    while (steps < VISIBLE_MAX) : (steps += 1) {
        const key = model.key(model, first);
        const h = cache.cached(key, width) orelse blk: {
            const measured = @max(@as(f32, 1), model.measure(model, first, width));
            cache.store(key, width, measured) catch |err| switch (err) {
                error.CacheFull => {},
                error.WindowFull, error.InvalidWidth, error.InvalidHeight => unreachable,
            };
            break :blk measured;
        };
        const extra = if (first < last) gap else 0;
        if (steps > 0 and sum + h + extra > viewport_height) return first + 1;
        sum += h + extra;
        if (first == 0) return 0;
        first -= 1;
    }
    return first;
}

pub fn new(
    comptime RowCtx: type,
    name: []const u8,
    state: *State,
    count: u32,
    row_ctx: *RowCtx,
    comptime row_key: fn (ctx: *const RowCtx, index: u32) u64,
    comptime measure_row: fn (
        user_ctx: *const RowCtx,
        ctx: *Context,
        index: u32,
        width: f32,
    ) f32,
    comptime build_row: fn (user_ctx: *RowCtx, index: u32, height: f32) Element,
    options: Options,
) Element {
    const Adapter = struct {
        model: measured_list.Model = .{ .key = key_fn, .measure = measure_fn },
        view_id: Id,
        measure_gen: u64,
        ctx: *Context,
        user_ctx: *const RowCtx,

        fn key_fn(model: *measured_list.Model, index: u32) measured_list.RowKey {
            const self: *@This() = @fieldParentPtr("model", model);
            return .{
                .view_id = self.view_id,
                .row_id = index,
                .generation = row_key(self.user_ctx, index) ^
                    (self.measure_gen *% 0x9e37_79b9_7f4a_7c15),
            };
        }

        fn measure_fn(model: *measured_list.Model, index: u32, width: f32) f32 {
            const self: *@This() = @fieldParentPtr("model", model);
            return @max(@as(f32, 1), measure_row(self.user_ctx, self.ctx, index, width));
        }
    };

    const Lower = struct {
        fn call(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
            const meta = window.meta_of(node);
            const data = window.get_slot(MeasuredListSlot, window.widget_of(node).data);
            const st = window.ref_of(State, data.state_ref);
            const user_ctx = window.ref_of(RowCtx, data.ctx_ref);
            const o = data.options;
            const width = if (meta.width != .fit) meta.width else o.width;
            const height: element.Sizing = if (o.height) |h|
                .{ .fixed = h }
            else if (meta.height != .fit)
                meta.height
            else
                .grow;

            // Read the previous frame's laid-out box before opening `id` into Clay.
            const prev_box = ctx.box_of(id);
            const has_box = if (prev_box) |b| b.width > 0 and b.height > 0 else false;
            if (o.height == null and !has_box) ctx.refresh(@src());
            const vp_w = if (has_box)
                prev_box.?.width
            else
                @max(@as(f32, 1), ctx.metrics.size.width);
            const vp_h = if (o.height) |h|
                @max(@as(f32, 1), h)
            else if (has_box)
                @max(ctx.metrics.line, prev_box.?.height)
            else
                @max(ctx.metrics.line, ctx.metrics.size.height);

            try element.box_open(ctx, id, .{
                .tag = meta.tag,
                .semantic = .group,
                .accessible_label = meta.label,
                .direction = .column,
                .width = width,
                .height = height,
                .clip_x = true,
                .clip_y = true,
            });
            defer ctx.close();
            const gap_px: f32 = @floatFromInt(ctx.metrics.space(o.gap));

            var adapter: Adapter = .{
                .view_id = id,
                .measure_gen = ctx.measure_generation,
                .ctx = ctx,
                .user_ctx = user_ctx,
            };
            const MeasuredBounds = @FieldType(scroll_file.ScrollListOptions, "measured");
            const measured_bounds: MeasuredBounds = if (data.count == 0) null else blk: {
                const last_first = first_ending_at(
                    &st.cache,
                    &adapter.model,
                    data.count - 1,
                    vp_w,
                    vp_h,
                    gap_px,
                );
                const reveal_first = if (o.reveal) |rev|
                    first_ending_at(
                        &st.cache,
                        &adapter.model,
                        @min(rev, data.count - 1),
                        vp_w,
                        vp_h,
                        gap_px,
                    )
                else
                    0;
                break :blk .{ .last_first = last_first, .reveal_first = reveal_first };
            };

            const win = try scroll_file.scroll_list_begin(ctx, @src(), data.count, .{
                .key = .{ .number = @backingInt(id) },
                .rows = 1,
                .row_height = vp_h,
                .width = .grow,
                .gap = o.gap,
                .wheel_area = id,
                .reveal = o.reveal,
                .force_reveal = o.force_reveal,
                .measured = measured_bounds,
            });
            defer scroll_file.scroll_list_end(ctx);

            if (data.count == 0) {
                st.last_first = 0;
                st.last_end = 0;
                st.cache.end_frame();
                return;
            }

            // Measure visible rows starting at `win.first` until `vp_h` is filled.
            const first = @min(win.first, data.count - 1);
            var end = first;
            var y: f64 = 0;
            while (end < data.count and y < vp_h and (end - first) < VISIBLE_MAX) : (end += 1) {
                const key = adapter.model.key(&adapter.model, end);
                const h = st.cache.cached(key, vp_w) orelse blk: {
                    const measured = adapter.model.measure(&adapter.model, end, vp_w);
                    st.cache.store(key, vp_w, measured) catch |err| switch (err) {
                        error.CacheFull => {},
                        error.WindowFull,
                        error.InvalidWidth,
                        error.InvalidHeight,
                        => unreachable,
                    };
                    break :blk measured;
                };
                st.heights[end - first] = h;
                y += h + (if (end > first) gap_px else 0);
            }
            st.last_first = first;
            st.last_end = end;

            for (first..end) |i| {
                const row_h = st.heights[i - first];
                const row_el = build_row(user_ctx, @intCast(i), row_h);
                if (window.failure) |err| return err;
                if (row_el != .none) _ = try window.lower_at(row_el, @intCast(i));
            }
            st.cache.end_frame();
        }
    };

    const window = elements.active_window();
    const state_ref = window.add_ref(state) orelse return .none;
    const ctx_ref = window.add_ref(row_ctx) orelse return .none;
    const index = window.alloc_slot(MeasuredListSlot, .{
        .state_ref = state_ref,
        .ctx_ref = ctx_ref,
        .count = count,
        .options = options,
    }) orelse return .none;
    return elements.widget(.{ .lower = Lower.call, .data = index }).id(name);
}
