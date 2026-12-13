//! Damage in physical pixels. Compare the ordered paint stream on each tile, not command IDs.
//! Fingerprints can reject a tile, but equality also requires an exact ordered stream match.
const std = @import("std");
const ymui = @import("ymui");
const font = @import("font.zig");
const paint = @import("paint.zig");
const scroll = @import("scroll.zig");
const scroll_hint = @import("scroll_hint.zig");
const toast_shadow = @import("toast_shadow.zig");
const Rgba = ymui.command.Rgba;
const Command = ymui.command.Command;
const Frame = ymui.command.Frame;
const assert = std.debug.assert;
const Wyhash = std.hash.Wyhash;

pub const TILE_SIZE: u32 = 64;
// 256 KiB for both frames. This includes an 8K display in either orientation.
const TILE_COUNT_MAX: u32 = 16 * 1024;
// One scratch pool for candidate clean tiles, shared across all unmatched operations.
// A tile that exhausts the pool repaints; other tiles can still prove an exact match.
const MEMBER_COUNT_MAX = 64 * 1024;
const DIRTY = std.math.maxInt(u32);
const Member = struct { op: u32, next: u32 };

pub const Result = struct { dirty_count: u32, total_count: u32 };

pub const Grid = struct {
    hashes: []u64,
    heads: []u32,
    members: []Member,
    member_count: u32 = 0,
    background: Rgba = .{},
    current: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    columns: u32 = 0,
    rows: u32 = 0,
    phase: enum { invalid, recording, pending, finished } = .invalid,
    all_dirty: bool = true,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Grid {
        const hashes = try gpa.alloc(u64, 2 * TILE_COUNT_MAX);
        errdefer gpa.free(hashes);
        const heads = try gpa.alloc(u32, TILE_COUNT_MAX);
        errdefer gpa.free(heads);
        return .{
            .hashes = hashes,
            .heads = heads,
            .members = try gpa.alloc(Member, MEMBER_COUNT_MAX),
        };
    }

    pub fn deinit(self: *Grid, gpa: std.mem.Allocator) void {
        gpa.free(self.members);
        gpa.free(self.heads);
        gpa.free(self.hashes);
        self.* = undefined;
    }

    /// Discard the comparison base, for example after the render target is lost.
    pub fn invalidate(self: *Grid) void {
        self.phase = .invalid;
    }

    /// False requests a full-render fallback. No add or finish is valid for that frame.
    pub fn begin(self: *Grid, width: u32, height: u32, background: Rgba, force: bool) bool {
        const columns = @divCeil(width, TILE_SIZE);
        const rows = @divCeil(height, TILE_SIZE);
        if (@as(u64, columns) * rows > TILE_COUNT_MAX or
            columns > TILE_COUNT_MAX or rows > TILE_COUNT_MAX)
        {
            self.invalidate();
            return false;
        }
        self.all_dirty = force or self.phase != .finished or self.width != width or
            self.height != height or !std.meta.eql(self.background, background);
        self.member_count = 0;
        @memset(self.heads[0 .. columns * rows], 0);
        self.background = background;
        self.phase = .recording;
        self.current = TILE_COUNT_MAX - self.current;
        self.width = width;
        self.height = height;
        self.columns = columns;
        self.rows = rows;
        @memset(self.hashes[self.current..][0 .. columns * rows], 0);
        return true;
    }

    pub fn reuse_hashes(self: *Grid) void {
        assert(self.phase == .recording);
        assert(!self.all_dirty);
        const previous = TILE_COUNT_MAX - self.current;
        const count = self.columns * self.rows;
        @memcpy(self.hashes[self.current..][0..count], self.hashes[previous..][0..count]);
    }

    pub fn add(self: *Grid, bounds: paint.PixelRect, fingerprint: u64) void {
        self.visit(bounds, .hash, fingerprint, {});
    }

    pub fn remember(self: *Grid, bounds: paint.PixelRect, op: u32) void {
        self.visit(bounds, .push, op, {});
    }

    pub fn confirm(self: *Grid, bounds: paint.PixelRect, op: u32, list: anytype) void {
        self.visit(bounds, .pop, op, list);
    }

    const Action = enum { hash, push, pop };

    fn visit(
        self: *Grid,
        bounds: paint.PixelRect,
        comptime action: Action,
        value: anytype,
        list: anytype,
    ) void {
        assert(self.phase == .recording);
        const x0 = @max(0, bounds.x);
        const y0 = @max(0, bounds.y);
        // Saturate before clamping: external coordinates can reach the signed integer limit.
        const x1 = @min(@as(i32, @intCast(self.width)), bounds.x +| bounds.width);
        const y1 = @min(@as(i32, @intCast(self.height)), bounds.y +| bounds.height);
        if (x1 <= x0 or y1 <= y0) return;
        const first = @as(u32, @intCast(x0)) / TILE_SIZE;
        const last = @divCeil(@as(u32, @intCast(x1)), TILE_SIZE);
        for (@as(u32, @intCast(y0)) / TILE_SIZE..@divCeil(@as(u32, @intCast(y1)), TILE_SIZE)) |y| {
            const row = y * self.columns;
            for (row + first..row + last) |i| {
                const hash = &self.hashes[self.current + i];
                if (action == .hash) {
                    hash.* = std.hash.Wyhash.hash(hash.*, std.mem.asBytes(&value));
                    continue;
                }
                const head = &self.heads[i];
                if (head.* == DIRTY or hash.* != self.hashes[TILE_COUNT_MAX - self.current + i])
                    continue;
                if (action == .push) {
                    if (self.member_count == MEMBER_COUNT_MAX) {
                        head.* = DIRTY;
                        continue;
                    }
                    self.members[self.member_count] = .{ .op = value, .next = head.* };
                    self.member_count += 1;
                    head.* = self.member_count;
                } else if (head.* == 0) {
                    head.* = DIRTY;
                } else {
                    const member = self.members[head.* - 1];
                    head.* = if (list.same(value, member.op)) member.next else DIRTY;
                }
            }
        }
    }

    /// Compute damage before the target commands have reached the driver.
    pub fn finish(self: *Grid) Result {
        assert(self.phase == .recording);
        self.phase = .pending;
        const count = self.columns * self.rows;
        if (self.all_dirty) return .{ .dirty_count = count, .total_count = count };
        const previous = TILE_COUNT_MAX - self.current;
        var dirty: u32 = 0;
        const current = self.hashes[self.current..][0..count];
        for (current, self.hashes[previous..][0..count], 0..) |a, b, i| {
            dirty += @intFromBool(a != b or self.heads[i] != 0);
        }
        return .{ .dirty_count = dirty, .total_count = count };
    }

    /// A target switch may drain the queue without reporting a submission failure.
    /// Check the active target first. Only publish damage after restoring the output.
    pub fn submit(self: *Grid, result: Result, b: anytype) @TypeOf(b.*).Error!void {
        assert(self.phase == .pending);
        errdefer self.invalidate();
        if (result.dirty_count != 0) {
            try b.flush();
            try b.restore_output();
        }
        try b.clip(null);
        self.commit();
    }

    fn commit(self: *Grid) void {
        assert(self.phase == .pending);
        self.phase = .finished;
    }

    pub fn is_dirty(self: *const Grid, tile_x: u32, tile_y: u32) bool {
        assert(self.phase == .pending or self.phase == .finished);
        assert(tile_x < self.columns and tile_y < self.rows);
        const i = tile_y * self.columns + tile_x;
        const previous = TILE_COUNT_MAX - self.current;
        return self.all_dirty or self.heads[i] != 0 or
            self.hashes[self.current + i] != self.hashes[previous + i];
    }

    pub fn tile_rect(self: *const Grid, x: u32, y: u32) paint.PixelRect {
        assert(x < self.columns and y < self.rows);
        const left = x * TILE_SIZE;
        const top = y * TILE_SIZE;
        return .{
            .x = @intCast(left),
            .y = @intCast(top),
            .width = @intCast(@min(TILE_SIZE, self.width - left)),
            .height = @intCast(@min(TILE_SIZE, self.height - top)),
        };
    }
};

const FADE_DEPTH_MAX: usize = 32;
const EMPTY_RECT: paint.PixelRect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

const HashTag = enum(u8) {
    rectangle,
    border,
    text,
    image,
    shape,
    overlay_start,
    overlay_end,
    shimmer,
    popup_shadow,
    composer_hill,
    caret,
};

fn f32_bits(value: f32) u32 {
    return if (value == 0) 0 else @bitCast(value);
}

fn hash_u8(h: *Wyhash, v: u8) void {
    h.update(&.{v});
}

fn hash_u16(h: *Wyhash, v: u16) void {
    h.update(std.mem.asBytes(&v));
}

fn hash_i16(h: *Wyhash, v: i16) void {
    h.update(std.mem.asBytes(&v));
}

fn hash_u32(h: *Wyhash, v: u32) void {
    h.update(std.mem.asBytes(&v));
}

fn hash_i32(h: *Wyhash, v: i32) void {
    h.update(std.mem.asBytes(&v));
}

fn hash_f32(h: *Wyhash, v: f32) void {
    hash_u32(h, f32_bits(v));
}

fn hash_rgba(h: *Wyhash, c: Rgba) void {
    h.update(&.{ c.r, c.g, c.b, c.a });
}

fn hash_pixel_rect(h: *Wyhash, r: paint.PixelRect) void {
    hash_i32(h, r.x);
    hash_i32(h, r.y);
    hash_i32(h, r.width);
    hash_i32(h, r.height);
}

fn hash_box(h: *Wyhash, box: ymui.metrics.Rect, rect: paint.PixelRect, scroll_offset_y: ?i32) void {
    if (scroll_offset_y) |shift| {
        hash_f32(h, box.x);
        hash_i32(h, rect.y +| shift);
        hash_f32(h, box.width);
        hash_f32(h, box.height);
    } else {
        hash_f32(h, box.x);
        hash_f32(h, box.y);
        hash_f32(h, box.width);
        hash_f32(h, box.height);
    }
}

fn hash_dash(h: *Wyhash, dash: ?ymui.command.Dash) void {
    if (dash) |d| {
        hash_u8(h, 1);
        hash_f32(h, d.on);
        hash_f32(h, d.off);
    } else {
        hash_u8(h, 0);
    }
}

fn hash_border_payload(
    h: *Wyhash,
    payload: @FieldType(Command.Kind, "border"),
    hairline: bool,
) void {
    hash_rgba(h, payload.color);
    hash_u16(h, payload.width.left);
    hash_u16(h, payload.width.right);
    hash_u16(h, payload.width.top);
    hash_u16(h, payload.width.bottom);
    hash_f32(h, payload.radius);
    hash_dash(h, payload.dash);
    hash_u8(h, @intFromBool(hairline));
}

fn hash_ink_slot(h: *Wyhash, slot: ?ymui.command.InkSlot) void {
    if (slot) |ink| {
        hash_u8(h, 1);
        hash_f32(h, ink.offset_y);
        hash_f32(h, ink.height);
        if (ink.kind) |k| {
            hash_u8(h, 1);
            hash_u8(h, @backingInt(k.role));
            hash_u8(h, @backingInt(k.style));
        } else {
            hash_u8(h, 0);
        }
        hash_u8(h, @backingInt(ink.center));
    } else {
        hash_u8(h, 0);
    }
}

fn mix_rect(base: u64, r: paint.PixelRect) u64 {
    var h = Wyhash.init(base);
    hash_pixel_rect(&h, r);
    return h.final();
}

fn expand_rect(r: paint.PixelRect, pad_x: i32, pad_y: i32) paint.PixelRect {
    if (r.is_empty()) return EMPTY_RECT;
    return .{
        .x = r.x -| pad_x,
        .y = r.y -| pad_y,
        .width = r.width +| (2 *| pad_x),
        .height = r.height +| (2 *| pad_y),
    };
}

fn union_rect(a: paint.PixelRect, b: paint.PixelRect) paint.PixelRect {
    if (a.is_empty()) return b;
    if (b.is_empty()) return a;
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x +| a.width, b.x +| b.width);
    const y1 = @max(a.y +| a.height, b.y +| b.height);
    return .{ .x = x0, .y = y0, .width = x1 -| x0, .height = y1 -| y0 };
}

fn hash_command_entry(
    frame: *const Frame,
    cmd: *const Command,
    index: usize,
    scale: paint.Scale,
    scroll_offset_y: ?i32,
    gpu_active: bool,
) struct { bounds: paint.PixelRect, hash: u64 } {
    const d = scale.density;
    var h = Wyhash.init(0x9e3779b97f4a7c15);
    switch (cmd.kind) {
        .rectangle => |payload| {
            const rect = paint.pixel_rect(cmd.box, d);
            if (rect.is_empty()) return .{ .bounds = EMPTY_RECT, .hash = 0 };
            if (payload.color.a == 0 and cmd.surface_distance == 0) {
                return .{ .bounds = EMPTY_RECT, .hash = 0 };
            }
            var bounds = rect;
            if (payload.radius > 0 or cmd.surface_distance != 0) {
                bounds = expand_rect(bounds, 1, 1);
            }
            if (payload.join_radius > 0) {
                const fit = @min(cmd.box.width, cmd.box.height) / 2;
                const join: i32 = paint.corner_pixels(@min(payload.join_radius, fit), rect, d);
                const flush_px: i32 = if (payload.flush_left > 0)
                    paint.corner_pixels(payload.flush_left, rect, d)
                else
                    0;
                bounds = .{
                    .x = bounds.x -| join,
                    .y = bounds.y,
                    .width = bounds.width +| (2 *| join),
                    .height = bounds.height +| flush_px,
                };
            }
            hash_u8(&h, @backingInt(HashTag.rectangle));
            hash_box(&h, cmd.box, rect, scroll_offset_y);
            hash_rgba(&h, payload.color);
            hash_f32(&h, payload.radius);
            hash_u8(&h, @intFromBool(payload.square_bottom));
            hash_f32(&h, payload.join_radius);
            hash_f32(&h, payload.flush_left);
            if (cmd.surface_distance != 0 and index + cmd.surface_distance < frame.commands.len) {
                const paired = &frame.commands[index + cmd.surface_distance];
                if (paired.kind == .border) {
                    hash_u8(&h, 1);
                    hash_border_payload(&h, paired.kind.border, paint.is_hairline(frame, cmd));
                } else {
                    hash_u8(&h, 0);
                }
            } else {
                hash_u8(&h, 0);
            }
            return .{ .bounds = bounds, .hash = h.final() };
        },
        .border => |payload| {
            if (cmd.surface_distance != 0 or payload.color.a == 0) {
                return .{ .bounds = EMPTY_RECT, .hash = 0 };
            }
            const rect = paint.pixel_rect(cmd.box, d);
            if (rect.is_empty()) return .{ .bounds = EMPTY_RECT, .hash = 0 };
            const bounds = if (payload.radius > 0 or payload.dash != null)
                expand_rect(rect, 1, 1)
            else
                rect;
            hash_u8(&h, @backingInt(HashTag.border));
            hash_box(&h, cmd.box, rect, scroll_offset_y);
            hash_border_payload(&h, payload, paint.is_hairline(frame, cmd));
            return .{ .bounds = bounds, .hash = h.final() };
        },
        .text => |payload| {
            const bytes = frame.bytes(payload.text);
            if (bytes.len == 0 or payload.color.a == 0) {
                return .{ .bounds = EMPTY_RECT, .hash = 0 };
            }
            const rect = paint.pixel_rect(cmd.box, d);
            const data = frame.user_data(cmd);
            var bounds = rect;
            if (data) |item| {
                if (item.icon != .none) {
                    const icon_scale = scale.ui * d;
                    const px_f = std.math.clamp(
                        @round(item.icon_em() * icon_scale),
                        font.PIXELS_MIN,
                        font.PIXELS_MAX,
                    );
                    const px: i32 = @intFromFloat(px_f);
                    bounds = expand_rect(rect, px, px);
                    if (payload.ink_slot) |ink| {
                        const slot_rect = paint.pixel_rect(.{
                            .x = cmd.box.x,
                            .y = cmd.box.y + ink.offset_y,
                            .width = @max(cmd.box.width, 1),
                            .height = @max(ink.height, 1),
                        }, d);
                        bounds = union_rect(bounds, expand_rect(slot_rect, px, px));
                    }
                } else {
                    const pad_x: i32 = @max(2, paint.to_pixel(2 * scale.ui, d));
                    const pad_y: i32 = @max(4, paint.to_pixel(6 * scale.ui, d));
                    bounds = expand_rect(rect, pad_x, pad_y);
                }
            } else {
                const pad_x: i32 = @max(2, paint.to_pixel(2 * scale.ui, d));
                const pad_y: i32 = @max(4, paint.to_pixel(6 * scale.ui, d));
                bounds = expand_rect(rect, pad_x, pad_y);
            }
            if (bounds.is_empty()) return .{ .bounds = EMPTY_RECT, .hash = 0 };
            hash_u8(&h, @backingInt(HashTag.text));
            hash_box(&h, cmd.box, rect, scroll_offset_y);
            hash_rgba(&h, payload.color);
            hash_ink_slot(&h, payload.ink_slot);
            if (data) |item| {
                hash_u8(&h, 1);
                hash_u8(&h, @backingInt(item.role));
                hash_u8(&h, @backingInt(item.type_style));
                hash_u16(&h, @backingInt(item.icon));
                hash_u8(&h, @backingInt(item.icon_size));
                hash_f32(&h, item.icon_pixels);
                hash_f32(&h, item.rotation);
                if (item.file_icon) |fi| {
                    hash_u8(&h, 1);
                    hash_u16(&h, @backingInt(fi));
                } else {
                    hash_u8(&h, 0);
                }
            } else {
                hash_u8(&h, 0);
            }
            hash_u32(&h, @intCast(bytes.len));
            h.update(bytes);
            return .{ .bounds = bounds, .hash = h.final() };
        },
        .image => |payload| {
            var bounds = paint.pixel_rect(cmd.box, d);
            if (payload.fallback) |fb| {
                bounds = union_rect(bounds, paint.pixel_rect(fb.box, d));
            }
            if (bounds.is_empty()) return .{ .bounds = EMPTY_RECT, .hash = 0 };
            hash_u8(&h, @backingInt(HashTag.image));
            hash_box(&h, cmd.box, paint.pixel_rect(cmd.box, d), scroll_offset_y);
            hash_rgba(&h, payload.color);
            if (payload.source) |src| {
                hash_u8(&h, 1);
                hash_u32(&h, @backingInt(src));
            } else {
                hash_u8(&h, 0);
            }
            hash_f32(&h, payload.uv.x);
            hash_f32(&h, payload.uv.y);
            hash_f32(&h, payload.uv.width);
            hash_f32(&h, payload.uv.height);
            hash_u8(&h, @backingInt(payload.mask));
            if (payload.fallback) |fb| {
                hash_u8(&h, 1);
                hash_box(&h, fb.box, paint.pixel_rect(fb.box, d), scroll_offset_y);
                hash_f32(&h, fb.text_size.height);
                hash_rgba(&h, fb.text_color);
                hash_f32(&h, fb.radius);
                const fb_bytes = frame.bytes(fb.text);
                hash_u32(&h, @intCast(fb_bytes.len));
                h.update(fb_bytes);
            } else {
                hash_u8(&h, 0);
            }
            return .{ .bounds = bounds, .hash = h.final() };
        },
        .shape => |shape_index| {
            const path = frame.shape(shape_index);
            const points = frame.points(path.points);
            const pad: i32 = @intFromFloat(@ceil((path.paint.width * 0.5 + 2.0) * d));
            const raw = paint.shape_pixels(cmd.box, d);
            const bounds = expand_rect(raw, pad, pad);
            if (bounds.is_empty()) return .{ .bounds = EMPTY_RECT, .hash = 0 };
            hash_u8(&h, @backingInt(HashTag.shape));
            hash_box(&h, cmd.box, raw, scroll_offset_y);
            hash_u8(&h, @backingInt(path.kind));
            hash_rgba(&h, path.fill);
            hash_f32(&h, path.paint.alpha);
            hash_f32(&h, path.paint.width);
            hash_u8(&h, @intFromBool(path.paint.closed));
            hash_dash(&h, path.paint.dash);
            hash_u32(&h, @intCast(points.len));
            for (points) |pt| {
                hash_f32(&h, pt.x);
                hash_f32(&h, pt.y);
            }
            return .{ .bounds = bounds, .hash = h.final() };
        },
        .custom => |effect| switch (effect) {
            .color => return .{ .bounds = EMPTY_RECT, .hash = 0 },
            .composer_hill => |hill| {
                if (cmd.box.height <= 0) return .{ .bounds = EMPTY_RECT, .hash = 0 };
                const center = cmd.box.x + cmd.box.width / 2;
                const reach = 37 * hill.scale;
                const headroom = 12 * hill.scale;
                const rect = paint.pixel_rect(.{
                    .x = center - reach,
                    .y = cmd.box.y - headroom,
                    .width = 2 * reach,
                    .height = cmd.box.height + headroom,
                }, d);
                if (rect.is_empty()) return .{ .bounds = EMPTY_RECT, .hash = 0 };
                hash_u8(&h, @backingInt(HashTag.composer_hill));
                hash_box(&h, cmd.box, rect, scroll_offset_y);
                hash_f32(&h, hill.scale);
                hash_rgba(&h, hill.color);
                return .{ .bounds = rect, .hash = h.final() };
            },
            .shimmer => |shine| {
                const rect = paint.pixel_rect(cmd.box, d);
                const pad_x: i32 = @max(2, paint.to_pixel(2 * scale.ui, d));
                const pad_y: i32 = @max(4, paint.to_pixel(6 * scale.ui, d));
                const bounds = expand_rect(rect, pad_x, pad_y);
                if (bounds.is_empty()) return .{ .bounds = EMPTY_RECT, .hash = 0 };
                hash_u8(&h, @backingInt(HashTag.shimmer));
                hash_box(&h, cmd.box, rect, scroll_offset_y);
                hash_f32(&h, shine.sweep.phase);
                hash_f32(&h, shine.sweep.width);
                hash_rgba(&h, shine.base);
                hash_rgba(&h, shine.peak);
                if (frame.user_data(cmd)) |item| {
                    hash_u8(&h, 1);
                    hash_u8(&h, @backingInt(item.role));
                    hash_u8(&h, @backingInt(item.type_style));
                } else {
                    hash_u8(&h, 0);
                }
                const bytes = frame.bytes(shine.text);
                hash_u32(&h, @intCast(bytes.len));
                h.update(bytes);
                return .{ .bounds = bounds, .hash = h.final() };
            },
            .popup_shadow => |shadow| {
                if (shadow.color.a == 0) return .{ .bounds = EMPTY_RECT, .hash = 0 };
                const rect = paint.pixel_rect(cmd.box, d);
                if (rect.is_empty()) return .{ .bounds = EMPTY_RECT, .hash = 0 };
                const bounds: paint.PixelRect = if (gpu_active) blk: {
                    const pad: i32 = @intFromFloat(@ceil((3.0 * shadow.blur + 2.0) * d));
                    const off_y = paint.to_pixel(shadow.offset_y, d);
                    break :blk .{
                        .x = rect.x -| pad,
                        .y = (rect.y +| off_y) -| pad,
                        .width = rect.width +| (2 *| pad),
                        .height = rect.height +| (2 *| pad),
                    };
                } else if (cmd.z == ymui.layer.Layer.toast.z()) blk: {
                    const geometry = toast_shadow.Shape.from(rect, shadow, d) orelse
                        return .{ .bounds = EMPTY_RECT, .hash = 0 };
                    break :blk geometry.bounds();
                } else blk: {
                    const pad: i32 = @intFromFloat(@ceil((shadow.blur + 1.0) * d));
                    const off_y = paint.to_pixel(shadow.offset_y, d);
                    break :blk .{
                        .x = rect.x -| pad,
                        .y = (rect.y +| off_y) -| pad,
                        .width = rect.width +| (2 *| pad),
                        .height = rect.height +| (2 *| pad),
                    };
                };
                hash_u8(&h, @backingInt(HashTag.popup_shadow));
                hash_i16(&h, cmd.z);
                hash_rgba(&h, shadow.color);
                hash_f32(&h, shadow.radius);
                hash_f32(&h, shadow.blur);
                hash_f32(&h, shadow.offset_y);
                return .{ .bounds = bounds, .hash = h.final() };
            },
        },
        .scissor_start, .scissor_end, .overlay_start, .overlay_end => unreachable,
    }
}

fn feed_rounded_underlay(
    cells: *scroll.Cache,
    rect: paint.PixelRect,
    r_u16: u16,
    color: Rgba,
    clip: paint.PixelRect,
) void {
    const r: i32 = r_u16;
    if (r == 0) {
        const hit = rect.intersect(clip);
        if (!hit.is_empty()) cells.add_static(hit, color, true);
        return;
    }
    const parts = [_]paint.PixelRect{
        .{ .x = rect.x + r, .y = rect.y, .width = rect.width - 2 * r, .height = r },
        .{ .x = rect.x, .y = rect.y + r, .width = rect.width, .height = rect.height - 2 * r },
        .{
            .x = rect.x + r,
            .y = rect.y + rect.height - r,
            .width = rect.width - 2 * r,
            .height = r,
        },
    };
    for (parts) |part| {
        const hit = part.intersect(clip);
        if (!hit.is_empty()) cells.add_static(hit, color, true);
    }
    const corner_boxes = [_]paint.PixelRect{
        .{ .x = rect.x, .y = rect.y, .width = r, .height = r },
        .{ .x = rect.x + rect.width - r, .y = rect.y, .width = r, .height = r },
        .{ .x = rect.x, .y = rect.y + rect.height - r, .width = r, .height = r },
        .{ .x = rect.x + rect.width - r, .y = rect.y + rect.height - r, .width = r, .height = r },
    };
    for (corner_boxes) |corner| {
        const hit = corner.intersect(clip);
        if (!hit.is_empty()) cells.add_static(hit, color, false);
    }
}

fn feed_scroll_underlay(
    cells: *scroll.Cache,
    frame: *const Frame,
    cmd: *const Command,
    index: usize,
    eff: paint.PixelRect,
    clip: paint.PixelRect,
    density: f32,
) void {
    if (cmd.kind == .rectangle) {
        const payload = cmd.kind.rectangle;
        if (payload.color.a == 255 and payload.join_radius == 0) {
            const rect = paint.pixel_rect(cmd.box, density);
            if (cmd.surface_distance == 0) {
                const fit = @min(cmd.box.width, cmd.box.height) / 2;
                const r = paint.corner_pixels(@min(payload.radius, fit), rect, density);
                feed_rounded_underlay(cells, rect, r, payload.color, clip);
                return;
            }
            if (index + cmd.surface_distance < frame.commands.len) {
                const paired = &frame.commands[index + cmd.surface_distance];
                if (paired.kind == .border) {
                    const b = paint.band(
                        paired.kind.border.width.left,
                        density,
                        paint.is_hairline(frame, cmd),
                    );
                    const inner: paint.PixelRect = .{
                        .x = rect.x + b,
                        .y = rect.y + b,
                        .width = rect.width - 2 * b,
                        .height = rect.height - 2 * b,
                    };
                    if (!inner.is_empty()) {
                        const inset = @as(f32, @floatFromInt(b)) / density;
                        const inner_rad = @max(0, payload.radius - inset);
                        const fit = @min(
                            @as(f32, @floatFromInt(inner.width)),
                            @as(f32, @floatFromInt(inner.height)),
                        ) / (2 * density);
                        const r = paint.corner_pixels(@min(inner_rad, fit), inner, density);
                        // Block border perimeter first, then record opaque inner fill strips.
                        cells.add_static(eff, .{}, false);
                        feed_rounded_underlay(cells, inner, r, payload.color, clip);
                        return;
                    }
                }
            }
        }
    }
    cells.add_static(eff, .{}, false);
}

/// Active scroll region paired with its cell cache for command-level scroll-blit hashing.
pub const ScrollRegion = struct {
    hint: scroll_hint.Pixels,
    cache: *scroll.Cache,
};

/// Hashes high-level `ymui.Command` records directly into `grid` tiles before any glyph or
/// primitive expansion. Populates `cmd_bounds` with each command's effective clipped pixel bounds
/// for dirty-region binning, and optionally updates `scroll_regions` for scroll-blit reuse.
pub fn hash_frame(
    grid: *Grid,
    frame: *const Frame,
    scale: paint.Scale,
    caret_color: Rgba,
    cmd_bounds: *std.ArrayList(paint.PixelRect),
    gpa: std.mem.Allocator,
    scroll_regions: []const ScrollRegion,
    gpu_active: bool,
) std.mem.Allocator.Error!void {
    assert(scroll_regions.len <= scroll_hint.MAX_REGIONS);
    const view: paint.PixelRect = .{
        .x = 0,
        .y = 0,
        .width = @intCast(grid.width),
        .height = @intCast(grid.height),
    };
    const density = scale.density;
    try cmd_bounds.resize(gpa, frame.commands.len);
    @memset(cmd_bounds.items, EMPTY_RECT);

    var clips: [paint.CLIP_DEPTH_MAX]paint.PixelRect = undefined;
    var clip_depth: usize = 0;
    var fades: [FADE_DEPTH_MAX]paint.PixelRect = undefined;
    var fade_depth: usize = 0;

    var scroll_ordinal: usize = 0;
    var scroll_clip_depth: [scroll_hint.MAX_REGIONS]usize = @splat(0);
    var in_scroll: [scroll_hint.MAX_REGIONS]bool = @splat(false);
    var after_scroll: [scroll_hint.MAX_REGIONS]bool = @splat(false);

    for (frame.commands, 0..) |*cmd, index| {
        const cur_clip = if (clip_depth == 0) view else clips[clip_depth - 1];
        const eff_clip = if (fade_depth == 0)
            cur_clip
        else
            cur_clip.intersect(fades[fade_depth - 1]);
        switch (cmd.kind) {
            .scissor_start => {
                scroll_ordinal += 1;
                for (scroll_regions, 0..) |reg, ri| {
                    if (scroll_ordinal == reg.hint.push) {
                        in_scroll[ri] = true;
                        scroll_clip_depth[ri] = clip_depth + 1;
                    }
                }
                const rect = paint.pixel_rect(cmd.box, density).intersect(cur_clip);
                if (clip_depth < clips.len) {
                    clips[clip_depth] = rect;
                    clip_depth += 1;
                }
                cmd_bounds.items[index] = if (fade_depth == 0)
                    rect
                else
                    rect.intersect(fades[fade_depth - 1]);
            },
            .scissor_end => {
                scroll_ordinal += 1;
                for (scroll_regions, 0..) |reg, ri| {
                    if (scroll_ordinal == reg.hint.pop) {
                        in_scroll[ri] = false;
                        after_scroll[ri] = true;
                    }
                }
                if (clip_depth > 0) {
                    clip_depth -= 1;
                    const rect = clips[clip_depth];
                    cmd_bounds.items[index] = if (fade_depth == 0)
                        rect
                    else
                        rect.intersect(fades[fade_depth - 1]);
                }
            },
            .overlay_start => |ov| {
                var region = paint.pixel_rect(cmd.box, density);
                region = if (region.is_empty()) view else region.intersect(view);
                region = region.intersect(eff_clip);
                if (fade_depth < fades.len) {
                    fades[fade_depth] = region;
                    fade_depth += 1;
                }
                cmd_bounds.items[index] = region;
                if (!region.is_empty()) {
                    var h = Wyhash.init(1);
                    hash_u8(&h, @backingInt(HashTag.overlay_start));
                    hash_u8(&h, ov.color.a);
                    hash_pixel_rect(&h, region);
                    grid.add(region, h.final());
                    for (scroll_regions, 0..) |reg, ri| {
                        if (in_scroll[ri]) {
                            var sh = Wyhash.init(1);
                            hash_u8(&sh, @backingInt(HashTag.overlay_start));
                            hash_u8(&sh, ov.color.a);
                            const shifted: paint.PixelRect = .{
                                .x = region.x,
                                .y = region.y +| reg.hint.offset_y,
                                .width = region.width,
                                .height = region.height,
                            };
                            hash_pixel_rect(&sh, shifted);
                            reg.cache.add_command(region, sh.final());
                        } else {
                            reg.cache.add_static(region, .{}, false);
                        }
                    }
                }
            },
            .overlay_end => {
                if (fade_depth > 0) {
                    fade_depth -= 1;
                    const region = fades[fade_depth];
                    cmd_bounds.items[index] = region;
                    if (!region.is_empty()) {
                        var h = Wyhash.init(2);
                        hash_u8(&h, @backingInt(HashTag.overlay_end));
                        hash_pixel_rect(&h, region);
                        grid.add(region, h.final());
                        for (scroll_regions, 0..) |reg, ri| {
                            if (in_scroll[ri]) {
                                var sh = Wyhash.init(2);
                                hash_u8(&sh, @backingInt(HashTag.overlay_end));
                                reg.cache.add_command(region, sh.final());
                            }
                        }
                    }
                }
            },
            else => {
                const entry = hash_command_entry(frame, cmd, index, scale, null, gpu_active);
                if (entry.bounds.is_empty()) continue;
                const eff = entry.bounds.intersect(eff_clip);
                if (eff.is_empty()) continue;
                cmd_bounds.items[index] = eff;
                grid.add(eff, mix_rect(entry.hash, eff));
                for (scroll_regions, 0..) |reg, ri| {
                    if (!in_scroll[ri] and !after_scroll[ri]) {
                        feed_scroll_underlay(reg.cache, frame, cmd, index, eff, eff_clip, density);
                    } else if (in_scroll[ri]) {
                        const offset_y = reg.hint.offset_y;
                        const s_entry = hash_command_entry(
                            frame,
                            cmd,
                            index,
                            scale,
                            offset_y,
                            gpu_active,
                        );
                        var sh = s_entry.hash;
                        if (clip_depth > scroll_clip_depth[ri]) {
                            const inner_clip = clips[clip_depth - 1];
                            sh = mix_rect(sh, .{
                                .x = inner_clip.x,
                                .y = inner_clip.y +| offset_y,
                                .width = inner_clip.width,
                                .height = inner_clip.height,
                            });
                        }
                        reg.cache.add_command(eff, sh);
                    } else {
                        reg.cache.add_static(eff, .{}, false);
                    }
                }
            },
        }
    }

    if (frame.extras.caret) |caret| {
        const box = paint.pixel_rect(caret.box, density);
        const thickness: i32 = @max(1, paint.to_pixel(paint.CARET_PIXELS, density));
        const raw: paint.PixelRect = switch (caret.shape) {
            .bar => .{ .x = box.x, .y = box.y, .width = @max(box.width, 2), .height = box.height },
            .block => box,
            .underline => .{
                .x = box.x,
                .y = box.y + box.height - thickness,
                .width = box.width,
                .height = thickness,
            },
        };
        const eff = raw.intersect(view);
        if (!eff.is_empty()) {
            var h = Wyhash.init(3);
            hash_u8(&h, @backingInt(HashTag.caret));
            hash_u8(&h, @backingInt(caret.shape));
            hash_u8(&h, @backingInt(caret.role));
            hash_box(&h, caret.box, box, null);
            hash_rgba(&h, caret_color);
            hash_pixel_rect(&h, eff);
            grid.add(eff, h.final());
            for (scroll_regions) |reg| reg.cache.add_static(eff, .{}, false);
        }
    }
}
test "damage follows old and new bounds on move and removal" {
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    const left: paint.PixelRect = .{ .x = -3, .y = 0, .width = 67, .height = 1 };
    const right: paint.PixelRect = .{ .x = 128, .y = 0, .width = 1, .height = 1 };
    try std.testing.expect(grid.begin(129, 65, .{}, false));
    grid.add(left, 1);
    try std.testing.expectEqual(Result{ .dirty_count = 6, .total_count = 6 }, grid.finish());
    grid.commit();
    const corner: paint.PixelRect = .{ .x = 128, .y = 64, .width = 1, .height = 1 };
    try std.testing.expectEqual(corner, grid.tile_rect(2, 1));
    try std.testing.expect(grid.begin(129, 65, .{}, false));
    grid.add(right, 2);
    try std.testing.expectEqual(2, grid.finish().dirty_count);
    try std.testing.expect(grid.is_dirty(0, 0));
    try std.testing.expect(grid.is_dirty(2, 0));
    try std.testing.expect(!grid.is_dirty(1, 0));
    grid.commit();
    try std.testing.expect(grid.begin(129, 65, .{}, false));
    try std.testing.expectEqual(1, grid.finish().dirty_count);
    try std.testing.expect(grid.is_dirty(2, 0));
}

test "cache submission publishes damage only after checked flush and target restoration" {
    const Driver = struct {
        const Error = error{ FlushFailed, RestoreFailed, WrongOrder };
        const Event = enum { flush, restore, clip };
        events: [3]Event = undefined,
        count: usize = 0,
        fail: ?Event,
        grid: *const Grid,

        fn record(d: *@This(), event: Event) Error!void {
            if (d.grid.phase != .pending or d.count == d.events.len) return error.WrongOrder;
            d.events[d.count] = event;
            d.count += 1;
        }
        fn flush(d: *@This()) Error!void {
            try d.record(.flush);
            if (d.fail == .flush) return error.FlushFailed;
        }
        fn restore_output(d: *@This()) Error!void {
            try d.record(.restore);
            if (d.fail == .restore) return error.RestoreFailed;
        }
        fn clip(d: *@This(), _: ?paint.PixelRect) Error!void {
            try d.record(.clip);
        }
    };
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    const events = [_]Driver.Event{ .flush, .restore, .clip };
    for ([_]?Driver.Event{ .flush, .restore, null }, 1..) |fail, calls| {
        try std.testing.expect(grid.begin(128, 64, .{}, false));
        const result = grid.finish();
        try std.testing.expectEqual(2, result.dirty_count);
        var driver: Driver = .{ .grid = &grid, .fail = fail };
        const submission = grid.submit(result, &driver);
        if (fail == .flush) {
            try std.testing.expectError(error.FlushFailed, submission);
        } else if (fail == .restore) {
            try std.testing.expectError(error.RestoreFailed, submission);
        } else try submission;
        try std.testing.expectEqualSlices(
            Driver.Event,
            events[0..calls],
            driver.events[0..driver.count],
        );
        const expected_phase: @TypeOf(grid.phase) = if (fail == null) .finished else .invalid;
        try std.testing.expectEqual(expected_phase, grid.phase);
    }
    try std.testing.expect(grid.begin(128, 64, .{}, false));
    try std.testing.expectEqual(0, grid.finish().dirty_count);
}

test "damage preserves order on overlapping tiles" {
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    const across: paint.PixelRect = .{ .x = 63, .y = 1, .width = 10, .height = 1 };
    const patch: paint.PixelRect = .{ .x = 64, .y = 0, .width = 5, .height = 5 };
    for (0..3) |frame| {
        try std.testing.expect(grid.begin(128, 64, .{}, false));
        if (frame == 2) grid.add(patch, 11);
        grid.add(across, 9);
        if (frame != 2) grid.add(patch, 11);
        const result = grid.finish();
        grid.commit();
        try std.testing.expectEqual(([_]u32{ 2, 0, 1 })[frame], result.dirty_count);
    }
    try std.testing.expect(!grid.is_dirty(0, 0));
    try std.testing.expect(grid.is_dirty(1, 0));
}

test "damage handles resize, background, force and explicit invalidation" {
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    for (0..7) |frame| {
        if (frame == 5) grid.invalidate();
        try std.testing.expect(grid.begin(if (frame == 0) 65 else 66, 64, .{
            .a = if (frame < 2) 0 else 1,
        }, frame == 3));
        const expected = [_]u32{ 2, 2, 2, 2, 0, 2, 0 };
        try std.testing.expectEqual(expected[frame], grid.finish().dirty_count);
        try std.testing.expectEqual(expected[frame] != 0, grid.is_dirty(0, 0));
        grid.commit();
    }
}

test "damage bounds capacity and invalidates after fallback" {
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    const width = TILE_COUNT_MAX * TILE_SIZE;
    try std.testing.expect(grid.begin(width, 1, .{}, false));
    try std.testing.expectEqual(TILE_COUNT_MAX, grid.finish().dirty_count);
    try std.testing.expect(!grid.begin(width + 1, 1, .{}, false));
    try std.testing.expect(!grid.begin(std.math.maxInt(u32), std.math.maxInt(u32), .{}, false));
    try std.testing.expect(grid.begin(width, 1, .{}, false));
    try std.testing.expectEqual(TILE_COUNT_MAX, grid.finish().dirty_count);
    try std.testing.expect(grid.begin(0, 1, .{}, false));
    try std.testing.expectEqual(Result{ .dirty_count = 0, .total_count = 0 }, grid.finish());
}

test "gui damage: a tile hash collision cannot hide changed paint" {
    const List = @import("replay.zig").List;
    const view: paint.PixelRect = .{ .x = 0, .y = 0, .width = 128, .height = 64 };
    const patch: paint.PixelRect = .{ .x = 4, .y = 7, .width = 16, .height = 16 };
    const neighbor: paint.PixelRect = .{ .x = 96, .y = 7, .width = 16, .height = 16 };
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    var list = try List.init(std.testing.allocator);
    defer list.deinit();
    var collision: u64 = 0;
    for ([_]u8{ 1, 0, 1 }, 0..) |red, frame| {
        try std.testing.expect(grid.begin(128, 64, .{}, false));
        list.reset(view);
        list.add_fill(view, .{ .a = 255 });
        list.add_fill(patch, .{ .r = red, .a = 127 });
        list.add_fill(neighbor, .{ .b = 72, .a = 255 });
        list.add_fill(patch, .{ .r = 1 - red, .a = 127 });
        list.fingerprint(&grid);
        _ = grid.finish();
        grid.commit();
        if (frame == 0) collision = grid.hashes[grid.current];
        // Give the cached tile the next frame's hash before any comparisons begin.
        if (frame == 1) grid.hashes[grid.current] = collision;
    }
    try std.testing.expect(grid.is_dirty(0, 0));
    try std.testing.expect(!grid.is_dirty(1, 0));
}
