//! A fixed-track grid with caller-owned tile coordinates and spans.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const ids = @import("ymui").id;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const TRACKS_MAX = 16;
pub const TILES_MAX = 32;
const TRACK_UNITS_MAX = 32;

pub const Tile = struct {
    column: u8 = 0,
    row: u8 = 0,
    columns: u8 = 1,
    rows: u8 = 1,
};

/// Reflow keeps the edited tile in place and relocates only intersecting tiles.
pub const Collision = enum { block, reflow };

pub const Options = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    columns: u8 = 3,
    rows: u8 = 2,
    /// A track pitch in cell widths or multiples of the pixel line height.
    column_units: u8 = 6,
    row_units: u8 = 3,
    gap: metrics.Space = .sm,
    collision: Collision = .block,
};

pub const TileOptions = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    min_columns: u8 = 1,
    min_rows: u8 = 1,
    move_tag: []const u8 = "",
    resize_tag: []const u8 = "",
    accessible_label: []const u8 = "Tile",
    /// Insets the handles and body without changing the tile bounds.
    padding: metrics.Space = .none,
};

pub const Grid = struct {
    columns: u8,
    rows: u8,
    pitch: metrics.Size,
    gap: f32,
    collision: Collision,
    disabled: bool,
    tab_index: u16,
};

/// Opens the board. For each tile call `tile_begin`, draw its content, then call `tile_end`.
pub fn grid_begin(ctx: *Context, src: SourceLocation, options: Options) Error!Grid {
    std.debug.assert(options.columns > 0);
    std.debug.assert(options.columns <= TRACKS_MAX);
    std.debug.assert(options.rows > 0);
    std.debug.assert(options.rows <= TRACKS_MAX);
    std.debug.assert(options.column_units <= TRACK_UNITS_MAX);
    std.debug.assert(options.row_units <= TRACK_UNITS_MAX);
    const pitch: metrics.Size = .{
        .width = ctx.metrics.line * units(options.column_units),
        .height = ctx.metrics.line * units(options.row_units),
    };
    const gap = ctx.metrics.gap(options.gap);
    std.debug.assert(pitch.width > gap);
    std.debug.assert(pitch.height > gap);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = "Tile grid",
        .width = .{ .fixed = pitch.width * units(options.columns) - gap },
        .height = .{ .fixed = pitch.height * units(options.rows) - gap },
        .clip_x = true,
        .clip_y = true,
    });
    return .{
        .columns = options.columns,
        .rows = options.rows,
        .pitch = pitch,
        .gap = gap,
        .collision = options.collision,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    };
}

pub fn grid_end(ctx: *Context) void {
    ctx.close();
}

const Mode = enum { move, resize };

/// Open one positioned tile. Keep the layout in a stable order or pass explicit tile keys.
/// Tab to either handle and use the arrows, or drag the handle. Cells round to the nearest
/// track. Reflow commits on release so traveling over a peer does not move it by accident.
/// If any displaced tile cannot fit, the entire edit is rejected. Handle disablement prevents
/// direct input, not relocation by another tile. Returns true when input changed the layout.
pub fn tile_begin(
    grid: Grid,
    ctx: *Context,
    src: SourceLocation,
    layout: []Tile,
    index: u32,
    options: TileOptions,
) Error!bool {
    std.debug.assert(layout.len <= TILES_MAX);
    std.debug.assert(index < layout.len);
    const before = layout[index];
    std.debug.assert(options.min_columns > 0);
    std.debug.assert(options.min_rows > 0);
    std.debug.assert(before.columns >= options.min_columns);
    std.debug.assert(before.rows >= options.min_rows);
    std.debug.assert(@as(u16, before.column) + before.columns <= grid.columns);
    std.debug.assert(@as(u16, before.row) + before.rows <= grid.rows);
    const key: ids.Key = if (options.key == .none) .{ .number = index } else options.key;
    const id = try ctx.make_id(src, key);
    var declaration = element.box_declaration(ctx, .{
        .width = .{ .fixed = grid.pitch.width * units(before.columns) - grid.gap },
        .height = .{ .fixed = grid.pitch.height * units(before.rows) - grid.gap },
        .direction = .column,
        .padding = options.padding,
        .fill = .surface,
        .radius = .card,
        .clip_x = true,
        .clip_y = true,
    });
    declaration.floating = .{
        .attach_to = .parent,
        .clip_to = .attached_parent,
        .pointer_capture_mode = .passthrough,
        .offset = .{
            .x = grid.pitch.width * units(before.column),
            .y = grid.pitch.height * units(before.row),
        },
    };
    try ctx.open(id, declaration, .{
        .tag = try ctx.add_tag(id, options.tag),
        .label = try ctx.add_text(options.accessible_label),
        .semantic = .group,
        .color = .surface,
        .radius = .card,
    });
    errdefer ctx.close();
    try handles(grid, ctx, src, layout, index, options);
    const changed = !std.meta.eql(before, layout[index]);
    if (changed) ctx.refresh(src);
    return changed;
}

pub fn tile_end(ctx: *Context) void {
    ctx.close();
}

fn handles(
    grid: Grid,
    ctx: *Context,
    src: SourceLocation,
    layout: []Tile,
    index: u32,
    options: TileOptions,
) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .width = .grow });
    defer ctx.close();
    const off = grid.disabled or options.disabled;
    const tab_index = grid.tab_index +| options.tab_index;
    for ([_]Mode{ .move, .resize }) |mode| {
        const id = try ctx.make_id(@src(), .{ .number = @backingInt(mode) });
        if (off and ctx.capture == id) ctx.capture_release(id);
        const hit = try element.interact(ctx, src, id, .{
            .disabled = off,
            .tab_index = tab_index,
            .tab = .field,
            .click = false,
        });
        if (hit.focused) {
            for (ctx.frame_events()) |*event| {
                if (event.handled) continue;
                const key = switch (event.data) {
                    .key => |key| key,
                    else => continue,
                };
                if (!key.mods.is_none()) continue;
                const delta: Delta = switch (key.code) {
                    .left => .{ .column = -1 },
                    .right => .{ .column = 1 },
                    .up => .{ .row = -1 },
                    .down => .{ .row = 1 },
                    else => continue,
                };
                apply(grid, layout, index, mode, layout[index], delta, options);
                ctx.handle(event, src);
            }
        }
        if (hit.target) |target| {
            try read_drag(grid, ctx, src, layout, index, target, mode, options);
        }
        try draw_handle(ctx, hit, off, mode, options);
    }
}

const Grab = struct { origin: metrics.Point = .{ .x = 0, .y = 0 }, tile: Tile = .{} };
const Delta = struct { column: i16 = 0, row: i16 = 0 };

fn read_drag(
    grid: Grid,
    ctx: *Context,
    src: SourceLocation,
    layout: []Tile,
    index: u32,
    target: context.Target,
    mode: Mode,
    options: TileOptions,
) Error!void {
    const grab = try ctx.state(Grab, target.id, 0, .{});
    for (ctx.frame_events()) |*event| {
        if (ctx.match(event, target, src) != .yes) continue;
        switch (event.data) {
            .focus_lost => if (ctx.capture == target.id) ctx.capture_release(target.id),
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                switch (mouse.action) {
                    .press => {
                        ctx.capture_set(target.id);
                        grab.* = .{ .origin = mouse.position, .tile = layout[index] };
                    },
                    .release => {
                        if (ctx.capture != target.id) continue;
                        const delta = drag_delta(grid, grab.origin, mouse.position);
                        apply(grid, layout, index, mode, grab.tile, delta, options);
                        ctx.capture_release(target.id);
                    },
                }
                ctx.handle(event, src);
            },
            .motion => |motion| {
                if (ctx.capture != target.id) continue;
                if (grid.collision == .reflow) continue;
                const delta = drag_delta(grid, grab.origin, motion.position);
                apply(grid, layout, index, mode, grab.tile, delta, options);
                ctx.handle(event, src);
            },
            else => {},
        }
    }
}

fn draw_handle(
    ctx: *Context,
    hit: element.Interaction,
    off: bool,
    mode: Mode,
    options: TileOptions,
) Error!void {
    var look = element.resolve(ctx, .subtle, .none, hit.states(false, off));
    if (hit.ring and ctx.metrics.unit == .pixel) {
        look.border = .focus;
        look.look.border = .focus;
    }
    const pixel = ctx.metrics.unit == .pixel;
    const height = ctx.metrics.control_height(.compact);
    try element.styled_open(ctx, hit.id, look, .{
        .tag = if (mode == .move) options.move_tag else options.resize_tag,
        .semantic = .button,
        .accessible_label = if (mode == .move) "Move tile" else "Resize tile",
        .width = if (mode == .move) .grow else .{ .fixed = if (pixel) height else 2 },
        .height = .{ .fixed = height },
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), if (mode == .move) "···" else "↘", .{
        .color = look.text(),
        .mods = look.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
}

fn apply(
    grid: Grid,
    layout: []Tile,
    index: u32,
    mode: Mode,
    start: Tile,
    delta: Delta,
    options: TileOptions,
) void {
    var candidate = start;
    switch (mode) {
        .move => {
            candidate.column = shifted(start.column, delta.column, 0, grid.columns - start.columns);
            candidate.row = shifted(start.row, delta.row, 0, grid.rows - start.rows);
        },
        .resize => {
            const columns = grid.columns - start.column;
            const rows = grid.rows - start.row;
            candidate.columns = shifted(start.columns, delta.column, options.min_columns, columns);
            candidate.rows = shifted(start.rows, delta.row, options.min_rows, rows);
        },
    }
    switch (grid.collision) {
        .block => {
            for (layout, 0..) |tile, slot| {
                if (slot == index) continue;
                if (intersects(candidate, tile)) return;
            }
            layout[index] = candidate;
        },
        .reflow => reflow(grid, layout, index, candidate),
    }
}

const Occupancy = [TRACKS_MAX]u16;

fn reflow(grid: Grid, layout: []Tile, index: u32, candidate: Tile) void {
    if (std.meta.eql(layout[index], candidate)) return;
    var occupied: Occupancy = @splat(0);
    var placements: [TILES_MAX]Tile = undefined;
    const proposed = placements[0..layout.len];
    @memcpy(proposed, layout);
    proposed[index] = candidate;
    reserve(&occupied, candidate);
    for (layout, 0..) |tile, slot| {
        if (slot == index or intersects(candidate, tile)) continue;
        reserve(&occupied, tile);
    }
    for (layout, 0..) |tile, slot| {
        if (slot == index or !intersects(candidate, tile)) continue;
        const replacement = nearest_fit(grid, &occupied, tile) orelse return;
        proposed[slot] = replacement;
        reserve(&occupied, replacement);
    }
    @memcpy(layout, proposed);
}

fn nearest_fit(grid: Grid, occupied: *const Occupancy, tile: Tile) ?Tile {
    var distance: u32 = TRACKS_MAX * 2;
    var best: ?Tile = null;
    for (0..grid.rows - tile.rows + 1) |row| {
        for (0..grid.columns - tile.columns + 1) |column| {
            const candidate: Tile = .{
                .row = @intCast(row),
                .column = @intCast(column),
                .rows = tile.rows,
                .columns = tile.columns,
            };
            const travel = @as(u32, @max(candidate.row, tile.row) - @min(candidate.row, tile.row)) +
                @max(candidate.column, tile.column) - @min(candidate.column, tile.column);
            if (travel >= distance or !vacant(occupied, candidate)) continue;
            best = candidate;
            distance = travel;
        }
    }
    return best;
}

fn reserve(occupied: *Occupancy, tile: Tile) void {
    const mask = column_mask(tile);
    for (occupied[tile.row..][0..tile.rows]) |*row| row.* |= mask;
}

fn vacant(occupied: *const Occupancy, tile: Tile) bool {
    const mask = column_mask(tile);
    for (occupied[tile.row..][0..tile.rows]) |row| if (row & mask != 0) return false;
    return true;
}

fn column_mask(tile: Tile) u16 {
    const ones = (@as(u32, 1) << @as(u5, @intCast(tile.columns))) - 1;
    return @intCast(ones << @as(u5, @intCast(tile.column)));
}

fn intersects(a: Tile, b: Tile) bool {
    return overlap(a.column, a.columns, b.column, b.columns) and
        overlap(a.row, a.rows, b.row, b.rows);
}

fn overlap(a: u8, a_span: u8, b: u8, b_span: u8) bool {
    return a < @as(u16, b) + b_span and b < @as(u16, a) + a_span;
}

fn drag_delta(grid: Grid, origin: metrics.Point, position: metrics.Point) Delta {
    return .{
        .column = rounded_tracks((position.x - origin.x) / grid.pitch.width),
        .row = rounded_tracks((position.y - origin.y) / grid.pitch.height),
    };
}

fn rounded_tracks(value: f32) i16 {
    const bound: f32 = TRACKS_MAX;
    if (!std.math.isFinite(value)) return 0;
    return @intFromFloat(@round(std.math.clamp(value, -bound, bound)));
}

fn shifted(value: u8, delta: i16, low: u8, high: u8) u8 {
    return @intCast(std.math.clamp(@as(i16, value) + delta, low, high));
}

fn units(value: u8) f32 {
    return @floatFromInt(value);
}
