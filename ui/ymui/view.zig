//! Retain the children of a single row. The caller opens and closes the same root on every
//! frame. A clean row has one layout marker instead of its children. Levi still places the
//! root among its siblings; at the marker we insert the recorded commands at that position.
//! The key includes constraints supplied by the parent. Keep floating layers, scroll offsets
//! and effects needed by the rest of the application outside a view.
const std = @import("std");
const context = @import("context.zig");
const layout_types = @import("layout_types.zig");
const cmd = @import("command.zig");
const hit_area = @import("hit_area.zig");
const metrics = @import("metrics.zig");
const focus = @import("focus.zig");
const Id = @import("id.zig").Id;
const Context = context.Context;
const Rect = metrics.Rect;
const Span = @import("event.zig").Span;
const assert = std.debug.assert;

pub const VIEWS_MAX = 32;
const ELEMENTS_MAX = 512;
const COMMANDS_MAX = 1024;
const TEXT_BYTES_MAX = 16384;
const NEST_MAX = 8;
const Slot = enum(u8) { _ };
const Mode = enum { absent, build, replay, compare, retained };
const Indexes = struct {
    data: u32,
    stops: u32,
    text: u32,
    probes: u32 = 0,
    unprobed: u16 = 0,
    fn at(ctx: *const Context) Indexes {
        return .{
            .data = @intCast(ctx.data.items.len),
            .stops = @intCast(ctx.tabs.stops.items.len),
            .text = @intCast(ctx.text.items.len),
            .probes = @intCast(ctx.probes.items.len),
            .unprobed = ctx.unprobed_ids_len,
        };
    }
};
const Hit = struct { id: Id, box: Rect };
const Snapshot = struct {
    data: [ELEMENTS_MAX]cmd.UserData = undefined,
    declarations: [ELEMENTS_MAX]context.Declaration = undefined,
    hits: [ELEMENTS_MAX]Hit = undefined,
    stops: [ELEMENTS_MAX]focus.TabStop = undefined,
    probes: [ELEMENTS_MAX]context.Probe = undefined,
    commands: [COMMANDS_MAX]cmd.Command = undefined,
    text: [TEXT_BYTES_MAX]u8 = undefined,
    count: Indexes = .{ .data = 0, .stops = 0, .text = 0, .probes = 0 },
    hits_len: u16 = 0,
    commands_len: u16 = 0,
};
const Row = struct {
    id: Id = .none,
    source: std.lang.SourceLocation = undefined,
    parent: ?Slot = null,
    key: u64 = 0,
    valid: bool = false,
    live: bool = false,
    wake: ?struct { time: u64, source: std.lang.SourceLocation } = null,
    mode: Mode = .absent,
    first: Indexes = undefined,
    limit: Indexes = undefined,
    box: Rect = .{},
    intrinsic: [2]layout_types.Dimensions = .{ .{}, .{} },
    path: [focus.group_depth_max]u16 = @splat(0),
    traps: [focus.group_depth_max]u16 = @splat(0),
    depth: u8 = 0,
    layer: @import("layer.zig").Layer = .page,
    reduce_motion: bool = false,
    snapshot: Snapshot = .{},
};
pub const Counts = struct {
    builds: u64 = 0,
    replays: u64 = 0,
    compares: u64 = 0,
    mismatches: u64 = 0,
};
pub const Store = struct {
    rows: []Row,
    boxes: std.hash_map.Auto(Id, Rect) = .empty,
    active_stack: [NEST_MAX]Slot = undefined,
    active_depth: u8 = 0,
    closing_stack: [NEST_MAX]Slot = undefined,
    closing_depth: u8 = 0,
    last_theme: cmd.Theme = .default,
    total: Counts = .{},
    bypass: bool = false,

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Store {
        var store: Store = .{ .rows = try gpa.alloc(Row, VIEWS_MAX) };
        errdefer gpa.free(store.rows);
        for (store.rows) |*row| row.* = .{};
        try store.boxes.ensureTotalCapacity(gpa, VIEWS_MAX * ELEMENTS_MAX);
        return store;
    }
    pub fn deinit(store: *Store, gpa: std.mem.Allocator) void {
        store.boxes.deinit(gpa);
        gpa.free(store.rows);
    }
    pub fn begin_frame(store: *Store, ctx: *const Context, input: *const context.Input) void {
        const changed = ctx.measure_generation != input.measure.generation or
            !std.meta.eql(input.metrics, ctx.metrics) or
            !std.meta.eql(store.last_theme, ctx.options.theme) or
            store.bypass;
        if (changed) store.last_theme = ctx.options.theme;
        for (store.rows) |*row| {
            if (row.mode == .absent) row.id = .none;
            row.valid = row.valid and row.mode != .absent and !changed;
            row.mode = .absent;
        }
        store.active_depth = 0;
        store.closing_depth = 0;
    }
    pub fn mark_live(store: *Store) void {
        for (store.active_stack[0..store.active_depth]) |slot| {
            store.rows[@backingInt(slot)].live = true;
        }
    }
    /// Marks `id` and its cached ancestors dirty while leaving sibling cached rows clean.
    pub fn invalidate(store: *Store, id: Id) void {
        if (id == .none) return;
        for (store.rows) |*row| {
            if (row.id != id) continue;
            row.valid = false;
            row.live = true;
            var parent = row.parent;
            while (parent) |slot| {
                const ancestor = &store.rows[@backingInt(slot)];
                ancestor.valid = false;
                ancestor.live = true;
                parent = ancestor.parent;
            }
            return;
        }
    }
    pub fn wake_at(store: *Store, time: u64, source: std.lang.SourceLocation) void {
        for (store.active_stack[0..store.active_depth]) |slot| {
            const row = &store.rows[@backingInt(slot)];
            if (row.wake) |wake| if (wake.time <= time) continue;
            row.wake = .{ .time = time, .source = source };
        }
    }
    pub fn cancel(store: *Store) void {
        for (store.rows) |*row| row.valid = false;
        store.active_depth = 0;
        store.closing_depth = 0;
    }
    /// A build that stopped early: the rows that built in this frame record nothing, as their
    /// children can be cut. A replayed row keeps its marker and draws its record.
    pub fn abandon(store: *Store) void {
        for (store.rows) |*row| {
            switch (row.mode) {
                .build, .compare => {
                    row.mode = .absent;
                    row.valid = false;
                },
                .absent, .replay, .retained => {},
            }
        }
        store.active_depth = 0;
        store.closing_depth = 0;
    }
};

/// Call immediately after opening the root. Build its children only on true, then call end.
/// Nested views are supported up to NEST_MAX depth. Oversized recordings never replace
/// immediate frame output.
pub fn begin(ctx: *Context, src: std.lang.SourceLocation, input_hash: u64) context.Error!bool {
    const store = &ctx.views;
    assert(store.active_depth < NEST_MAX and store.closing_depth < NEST_MAX);
    const id = ctx.scope.items[ctx.scope.items.len - 1];
    var available: ?usize = null;
    const index = for (store.rows, 0..) |*row, i| {
        if (row.id == id) break i;
        if (row.mode == .absent and (row.id == .none or available == null)) available = i;
    } else available orelse return error.ViewsFull;
    const row = &store.rows[index];
    assert(row.mode == .absent);
    const slot: Slot = @fromBackingInt(@as(u8, @intCast(index)));
    // Build the subtree when the pointer, relevant events, focus, or capture touch it.
    const near = hit_area.near(ctx.metrics.unit, row.box);
    const interactive = near.contains(ctx.pointer_position) or events_touch(ctx, near) or
        owns_input(row, ctx.focus, ctx.capture);
    const clean = !store.bypass and row.valid and row.id == id and row.key == input_hash and
        !row.live and
        !interactive and
        (row.wake == null or ctx.now_ms < row.wake.?.time) and
        row.layer == ctx.layer and row.depth == ctx.tabs.depth and
        std.mem.eql(u16, &row.path, &ctx.tabs.path) and
        std.mem.eql(u16, &row.traps, &ctx.tabs.traps);
    row.parent = if (store.active_depth > 0) store.active_stack[store.active_depth - 1] else null;
    row.source = src;
    row.key = input_hash;
    row.id = id;
    row.depth = ctx.tabs.depth;
    row.path = ctx.tabs.path;
    row.traps = ctx.tabs.traps;
    row.layer = ctx.layer;
    row.reduce_motion = ctx.reduce_motion;
    row.first = .at(ctx);
    row.live = interactive;
    store.closing_stack[store.closing_depth] = slot;
    store.closing_depth += 1;
    if (clean and !ctx.options.view_compare) {
        row.mode = .replay;
        row.valid = false; // Only a marker reached by the solver can renew the record.
        retain_descendants(store, slot);
        try replay_declarations(ctx, row, slot);
        if (row.wake) |wake| ctx.wake_at(wake.time, wake.source);
        store.total.replays += 1;
        return false;
    }
    row.wake = null;
    store.active_stack[store.active_depth] = slot;
    store.active_depth += 1;
    row.mode = if (clean) .compare else .build;
    if (!clean) store.total.builds += 1;
    return true;
}

fn retain_descendants(store: *Store, parent: Slot) void {
    // Keep nested child snapshots alive while their ancestor replays instead of building.
    for (store.rows, 0..) |*child, i| {
        if (child.parent == parent and child.valid and child.mode == .absent) {
            child.mode = .retained;
            retain_descendants(store, @fromBackingInt(@as(u8, @intCast(i))));
        }
    }
}

pub fn end(ctx: *Context) void {
    assert(ctx.views.active_depth > 0);
    ctx.views.active_depth -= 1;
    const slot = ctx.views.active_stack[ctx.views.active_depth];
    ctx.views.rows[@backingInt(slot)].limit = .at(ctx);
}

fn events_touch(ctx: *const Context, box: Rect) bool {
    for (ctx.events.items) |ev| {
        switch (ev.data) {
            .mouse => |m| if (box.contains(m.position)) return true,
            .motion => |m| if (box.contains(m.position)) return true,
            .wheel => |w| if (box.contains(w.position)) return true,
            .pinch => |p| if (box.contains(p.position)) return true,
            .drop => |d| if (d.source != .pointer or box.contains(d.position)) return true,
            .wake => {},
            .key => |k| if (k.code == .tab or k.code == .escape) return true,
            .paste, .compose => {},
            .resize, .focus_gained, .focus_lost => return true,
        }
    }
    return false;
}

fn owns_input(row: *const Row, focused: Id, capture_id: Id) bool {
    if (!row.valid or (focused == .none and capture_id == .none)) return false;
    if (row.id == focused or row.id == capture_id) return true;
    for (row.snapshot.data[0..row.snapshot.count.data]) |data| {
        if (data.id == focused or data.id == capture_id) return true;
    }
    return false;
}

pub fn closed(ctx: *Context, id: Id) void {
    if (ctx.views.closing_depth == 0) return;
    const slot = ctx.views.closing_stack[ctx.views.closing_depth - 1];
    const row = &ctx.views.rows[@backingInt(slot)];
    if (row.id != id) return;
    assert(ctx.views.active_depth == 0 or
        ctx.views.active_stack[ctx.views.active_depth - 1] != slot);
    ctx.views.closing_depth -= 1;
}

fn shift_span(span: Span, from: u32, to: u32) Span {
    if (span.len == 0) return .empty;
    return .{ .start = span.start - from + to, .len = span.len };
}
fn shift_data(data: cmd.UserData, from: u32, to: u32) cmd.UserData {
    var out = data;
    inline for (.{ "contents", "label", "link", "marks", "tag" }) |field| {
        @field(out, field) = shift_span(@field(data, field), from, to);
    }
    return out;
}
fn moved(box: Rect, x: f32, y: f32) Rect {
    return .{ .x = box.x + x, .y = box.y + y, .width = box.width, .height = box.height };
}
fn shift_command(item: cmd.Command, from: Indexes, to: Indexes, x: f32, y: f32) cmd.Command {
    var out = item;
    if (item.data != .none)
        out.data = @fromBackingInt(@backingInt(item.data) - from.data + to.data);
    if (item.kind == .text)
        out.kind.text.text = shift_span(item.kind.text.text, from.text, to.text);
    if (item.kind == .custom and item.kind.custom == .shimmer) {
        const span = item.kind.custom.shimmer.text;
        out.kind.custom.shimmer.text = shift_span(span, from.text, to.text);
    }
    switch (item.kind) {
        .scissor_end, .overlay_end => {},
        else => out.box = moved(item.box, x, y),
    }
    return out;
}
const ZERO: Indexes = .{ .data = 0, .stops = 0, .text = 0 };

fn replay_declarations(ctx: *Context, row: *const Row, slot: Slot) context.Error!void {
    const s = &row.snapshot;
    if (row.first.data + s.count.data > ctx.options.elements_max or
        ctx.ids.count() + s.count.data > ctx.options.elements_max or
        row.first.stops + s.count.stops > ctx.tabs.stops.capacity or
        ctx.probes.items.len + s.count.probes > ctx.probes.capacity)
    {
        ctx.note_overflow(row.source);
        return error.ElementsFull;
    }
    _ = try ctx.add_text(s.text[0..s.count.text]);
    for (s.data[0..s.count.data], s.declarations[0..s.count.data]) |local, decl| {
        const data = shift_data(local, 0, row.first.text);
        ctx.data.appendAssumeCapacity(data);
        ctx.ids.putAssumeCapacityNoClobber(data.id, decl);
        if (data.tag.len != 0) {
            if (ctx.tags.items.len == ctx.tags.capacity) return error.ElementsFull;
            ctx.record_tag(data.id, data.tag);
        }
    }
    ctx.tabs.stops.appendSliceAssumeCapacity(s.stops[0..s.count.stops]);
    ctx.probes.appendSliceAssumeCapacity(s.probes[0..s.count.probes]);
    const marker = @import("id.zig").make(row.id, @src(), .none);
    ctx.open_view_marker(marker, @backingInt(slot), row.intrinsic[0]);
}

/// Expand a replayed view slot in layout order, inside the current clip and before the row's
/// border.
pub fn draw_marker_slot(ctx: *Context, slot_index: u8) context.Error!bool {
    if (slot_index >= VIEWS_MAX) return false;
    const row = &ctx.views.rows[slot_index];
    assert(row.mode == .replay);
    const box = ctx.layout_box(row.id) orelse return true;
    const s = &row.snapshot;
    if (ctx.commands.items.len + s.commands_len > ctx.options.commands_max)
        return error.CommandsFull;
    for (s.commands[0..s.commands_len]) |item| {
        ctx.commands.appendAssumeCapacity(shift_command(item, ZERO, row.first, box.x, box.y));
    }
    for (s.hits[0..s.hits_len]) |hit| {
        ctx.views.boxes.putAssumeCapacity(hit.id, moved(hit.box, box.x, box.y));
    }
    const size_changed = box.width != row.box.width or box.height != row.box.height;
    if (size_changed) {
        row.live = true;
        row.valid = false;
        row.box = box;
        ctx.redo_frame(@src());
        return true;
    }
    const near = hit_area.near(ctx.metrics.unit, box);
    if (!std.meta.eql(box, row.box) or near.contains(ctx.pointer_position)) {
        row.live = true;
        ctx.refresh(@src());
    }
    row.box = box;
    row.valid = true;
    return true;
}

fn capture(out: *Snapshot, ctx: *const Context, row: *const Row, box: Rect) bool {
    const first = row.first;
    const n = row.limit;
    out.count = .{
        .data = n.data - first.data,
        .stops = n.stops - first.stops,
        .text = n.text - first.text,
        .probes = n.probes - first.probes,
    };
    if (out.count.data > ELEMENTS_MAX or out.count.stops > ELEMENTS_MAX or
        out.count.probes > ELEMENTS_MAX or out.count.text > TEXT_BYTES_MAX) return false;
    @memcpy(out.stops[0..out.count.stops], ctx.tabs.stops.items[first.stops..n.stops]);
    @memcpy(out.probes[0..out.count.probes], ctx.probes.items[first.probes..n.probes]);
    // Synthesize hover probes for first-mount interactive children whose `target_of` returned
    // null before layout (`ctx.in_frame == false` here so `target_of` resolves laid-out boxes).
    if (n.unprobed > first.unprobed) {
        const end_u = @min(@as(usize, n.unprobed), ctx.unprobed_ids.len);
        const start_u = @min(@as(usize, first.unprobed), end_u);
        for (ctx.unprobed_ids[start_u..end_u]) |uid| {
            if (ctx.target_of(uid)) |target| {
                if (out.count.probes >= ELEMENTS_MAX) return false;
                out.probes[out.count.probes] = .{ .target = target };
                out.count.probes += 1;
            }
        }
    }
    @memcpy(out.text[0..out.count.text], ctx.text.items[first.text..n.text]);
    out.hits_len = 0;
    for (ctx.data.items[first.data..n.data], 0..) |data, i| {
        // A supplied span into another part of the frame is not replayable.
        for ([_]Span{ data.contents, data.label, data.link, data.marks, data.tag }) |span| {
            if (span.len > 0 and (span.start < first.text or span.start + span.len > n.text))
                return false;
        }
        out.data[i] = shift_data(data, first.text, 0);
        out.declarations[i] = ctx.ids.get(data.id) orelse return false;
        if (ctx.box_of(data.id)) |target| {
            out.hits[out.hits_len] = .{ .id = data.id, .box = moved(target, -box.x, -box.y) };
            out.hits_len += 1;
        }
    }
    out.commands_len = 0;
    // Closing commands have no user data. Include each close paired with an owned open.
    var open: u32 = 0;
    for (ctx.commands.items) |item| {
        const local = item.data != .none and @backingInt(item.data) >= first.data and
            @backingInt(item.data) < n.data;
        const close = item.kind == .scissor_end or item.kind == .overlay_end;
        if (!local and !(close and open > 0)) continue;
        if (out.commands_len == COMMANDS_MAX) return false;
        if (item.kind == .scissor_start or item.kind == .overlay_start) open += 1;
        if (close) open -= 1;
        out.commands[out.commands_len] = shift_command(item, first, ZERO, -box.x, -box.y);
        out.commands_len += 1;
    }
    return open == 0;
}

const Difference = struct {
    part: enum { command, data, text, hitbox, tab_stop, limit },
    index: usize,
};

fn first_diff(comptime T: type, a: []const T, b: []const T) ?usize {
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n], 0..) |left, right, i| if (!std.meta.eql(left, right)) return i;
    return if (a.len == b.len) null else n;
}

fn difference(a: *const Snapshot, b: *const Snapshot) ?Difference {
    const commands = a.commands[0..a.commands_len];
    const actual = b.commands[0..b.commands_len];
    for (0..@min(commands.len, actual.len)) |i| {
        const x = commands[i];
        const y = actual[i];
        if (!std.meta.eql(x, y)) return .{ .part = .command, .index = i };
        if (x.data != .none and
            !std.meta.eql(a.data[@backingInt(x.data)], b.data[@backingInt(y.data)]))
            return .{ .part = .command, .index = i };
        if (x.kind == .text) {
            const span = x.kind.text.text;
            const start = span.start;
            if (!std.mem.eql(u8, a.text[start..][0..span.len], b.text[start..][0..span.len]))
                return .{ .part = .command, .index = i };
        }
    }
    if (commands.len != actual.len)
        return .{ .part = .command, .index = @min(commands.len, actual.len) };
    if (first_diff(cmd.UserData, a.data[0..a.count.data], b.data[0..b.count.data])) |i|
        return .{ .part = .data, .index = i };
    if (first_diff(u8, a.text[0..a.count.text], b.text[0..b.count.text])) |i|
        return .{ .part = .text, .index = i };
    if (first_diff(Hit, a.hits[0..a.hits_len], b.hits[0..b.hits_len])) |i|
        return .{ .part = .hitbox, .index = i };
    if (first_diff(focus.TabStop, a.stops[0..a.count.stops], b.stops[0..b.count.stops])) |i|
        return .{ .part = .tab_stop, .index = i };
    return null;
}

pub fn finish_frame(ctx: *Context) context.Error!void {
    if (ctx.views.bypass) return;
    for (ctx.views.rows) |*row| {
        if (row.mode != .build and row.mode != .compare) continue;
        row.valid = false;
        const box = ctx.layout_box(row.id) orelse continue;
        // A culled row may have an incomplete draw list. Never retain a partial recording.
        if (box.x < 0 or box.y < 0 or box.x + box.width > ctx.metrics.size.width or
            box.y + box.height > ctx.metrics.size.height) continue;
        if (row.mode == .compare) {
            var actual: Snapshot = undefined;
            const recorded = capture(&actual, ctx, row, box);
            const mismatch = if (recorded)
                difference(&row.snapshot, &actual)
            else
                Difference{ .part = .limit, .index = 0 };
            ctx.views.total.compares += 1;
            if (mismatch) |diff| {
                ctx.views.total.mismatches += 1;
                std.log.warn("{s}:{d}:{d}: view {x} differs at {t} {d}", .{
                    row.source.file,
                    row.source.line,
                    row.source.column,
                    @backingInt(row.id),
                    diff.part,
                    diff.index,
                });
            }
            if (!recorded) continue;
            row.snapshot = actual;
        } else if (!capture(&row.snapshot, ctx, row, box)) continue;
        row.live = row.live or hit_area.near(ctx.metrics.unit, box).contains(ctx.pointer_position);
        row.valid = true;
        row.box = box;
        const raw = ctx.unrounded_size_of(row.id) orelse metrics.Size{
            .width = box.width,
            .height = box.height,
        };
        row.intrinsic[0] = .{ .width = raw.width, .height = raw.height };
        row.intrinsic[1] = row.intrinsic[0];
    }
}
