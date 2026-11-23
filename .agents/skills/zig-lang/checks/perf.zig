//! Compile-verified examples for references/performance-memory.md (Zig 0.17.1).
//! Run: zig test checks/perf.zig
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

// 1. Typed index instead of a pointer. `none` is a sentinel, so an optional costs no extra byte.
const NodeIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    fn from(i: usize) NodeIndex {
        const raw: u32 = @intCast(i);
        assert(raw != @backingInt(NodeIndex.none));
        return @fromBackingInt(raw);
    }
    fn index(n: NodeIndex) u32 {
        assert(n != .none);
        return @backingInt(n);
    }
};

// 2. AST in struct-of-arrays: a small fixed node + an `extra` array for variable-size children.
const Tag = enum(u8) { number, add, call };
const Node = struct {
    tag: Tag,
    token: u32,
    data: Data,
    /// Meaning depends on `tag`: two children, or a range in `extra`.
    const Data = struct { lhs: u32, rhs: u32 };
};

const Ast = struct {
    nodes: std.MultiArrayList(Node) = .empty,
    extra: std.ArrayList(u32) = .empty,

    fn deinit(ast: *Ast, gpa: Allocator) void {
        ast.nodes.deinit(gpa);
        ast.extra.deinit(gpa);
    }
    fn add(ast: *Ast, gpa: Allocator, node: Node) !NodeIndex {
        try ast.nodes.append(gpa, node);
        return .from(ast.nodes.len - 1);
    }
    /// call: lhs = callee, rhs = start of `[count, arg0, arg1, ...]` in `extra`.
    fn add_call(ast: *Ast, gpa: Allocator, callee: NodeIndex, args: []const NodeIndex) !NodeIndex {
        const start: u32 = @intCast(ast.extra.items.len);
        try ast.extra.append(gpa, @intCast(args.len));
        for (args) |a| try ast.extra.append(gpa, a.index());
        const data: Node.Data = .{ .lhs = callee.index(), .rhs = start };
        return ast.add(gpa, .{ .tag = .call, .token = 0, .data = data });
    }
    fn call_args(ast: *const Ast, call: NodeIndex) []const u32 {
        const data = ast.nodes.items(.data)[call.index()];
        const count = ast.extra.items[data.rhs];
        return ast.extra.items[data.rhs + 1 ..][0..count];
    }
};

test "ast: indices, SoA, extra data" {
    const gpa = std.testing.allocator;
    var ast: Ast = .{};
    defer ast.deinit(gpa);
    const f = try ast.add(gpa, .{ .tag = .number, .token = 0, .data = .{ .lhs = 0, .rhs = 0 } });
    const one = try ast.add(gpa, .{ .tag = .number, .token = 1, .data = .{ .lhs = 1, .rhs = 0 } });
    const two = try ast.add(gpa, .{ .tag = .number, .token = 2, .data = .{ .lhs = 2, .rhs = 0 } });
    const c = try ast.add_call(gpa, f, &.{ one, two });
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, ast.call_args(c));
    // A loop over tags touches only the tag array: 1 byte per node.
    var calls: u32 = 0;
    for (ast.nodes.items(.tag)) |t| calls += @intFromBool(t == .call);
    try std.testing.expectEqual(1, calls);
}

// 3. Generational handles: a stale handle fails instead of reaching the new item.
fn Pool(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Handle = packed struct(u64) { index: u32, generation: u32 };

        items: std.ArrayList(T) = .empty,
        generations: std.ArrayList(u32) = .empty,
        free: std.ArrayList(u32) = .empty,

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.items.deinit(gpa);
            self.generations.deinit(gpa);
            self.free.deinit(gpa);
        }
        pub fn add(self: *Self, gpa: Allocator, value: T) !Handle {
            if (self.free.pop()) |index| {
                self.items.items[index] = value;
                return .{ .index = index, .generation = self.generations.items[index] };
            }
            try self.items.ensureUnusedCapacity(gpa, 1);
            try self.generations.ensureUnusedCapacity(gpa, 1);
            // Reserve the free-list slot now, so `remove` never allocates.
            try self.free.ensureTotalCapacity(gpa, self.items.items.len + 1);
            const index: u32 = @intCast(self.items.items.len);
            self.items.appendAssumeCapacity(value);
            self.generations.appendAssumeCapacity(0);
            return .{ .index = index, .generation = 0 };
        }
        pub fn get(self: *Self, h: Handle) ?*T {
            if (h.index >= self.items.items.len) return null;
            if (self.generations.items[h.index] != h.generation) return null;
            return &self.items.items[h.index]; // use now; do not keep across add
        }
        pub fn remove(self: *Self, h: Handle) void {
            assert(self.get(h) != null);
            self.generations.items[h.index] +%= 1;
            self.free.appendAssumeCapacity(h.index);
        }
    };
}

test "generational handles" {
    const gpa = std.testing.allocator;
    var pool: Pool([]const u8) = .{};
    defer pool.deinit(gpa);
    const a = try pool.add(gpa, "a");
    pool.remove(a);
    const b = try pool.add(gpa, "b"); // same slot, next generation
    try std.testing.expectEqual(a.index, b.index);
    try std.testing.expect(pool.get(a) == null);
    try std.testing.expectEqualStrings("b", pool.get(b).?.*);
}

// 4. String interning: bytes in one array, ids are offsets. The map stores ids, not slices,
// so growing `bytes` never leaves a dangling key (adapted hash map context).
const StringId = enum(u32) { _ };
const Strings = struct {
    bytes: std.ArrayList(u8) = .empty,
    map: Map = .empty,

    const max_load = std.hash_map.default_max_load_percentage;
    const Map = std.HashMapUnmanaged(StringId, void, Context, max_load);

    const Context = struct {
        bytes: []const u8,
        pub fn hash(ctx: Context, id: StringId) u64 {
            return std.hash.Wyhash.hash(0, slice_at(ctx.bytes, id));
        }
        pub fn eql(ctx: Context, a: StringId, b: StringId) bool {
            _ = ctx;
            return a == b;
        }
    };
    const Adapter = struct {
        bytes: []const u8,
        pub fn hash(_: Adapter, key: []const u8) u64 {
            return std.hash.Wyhash.hash(0, key);
        }
        pub fn eql(ctx: Adapter, key: []const u8, id: StringId) bool {
            return std.mem.eql(u8, key, slice_at(ctx.bytes, id));
        }
    };
    /// Layout: [len: u32 little endian][bytes]; the id is the offset of len.
    fn slice_at(bytes: []const u8, id: StringId) []const u8 {
        const at = @backingInt(id);
        const len = std.mem.readInt(u32, bytes[at..][0..4], .little);
        return bytes[at + 4 ..][0..len];
    }
    fn deinit(s: *Strings, gpa: Allocator) void {
        s.bytes.deinit(gpa);
        s.map.deinit(gpa);
    }
    fn intern(s: *Strings, gpa: Allocator, text: []const u8) !StringId {
        const adapter: Adapter = .{ .bytes = s.bytes.items };
        const context: Context = .{ .bytes = s.bytes.items };
        const gop = try s.map.getOrPutContextAdapted(gpa, text, adapter, context);
        if (gop.found_existing) return gop.key_ptr.*;
        errdefer s.map.removeByPtr(gop.key_ptr);
        const id: StringId = @fromBackingInt(@as(u32, @intCast(s.bytes.items.len)));
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(text.len), .little);
        try s.bytes.appendSlice(gpa, &len);
        try s.bytes.appendSlice(gpa, text);
        gop.key_ptr.* = id;
        return id;
    }
    fn get(s: *const Strings, id: StringId) []const u8 {
        return slice_at(s.bytes.items, id);
    }
};

test "interned strings by offset" {
    const gpa = std.testing.allocator;
    var s: Strings = .{};
    defer s.deinit(gpa);
    const a = try s.intern(gpa, "print");
    const b = try s.intern(gpa, "pairs");
    try std.testing.expectEqual(a, try s.intern(gpa, "print"));
    try std.testing.expect(a != b);
    try std.testing.expectEqualStrings("pairs", s.get(b));
}

// 5. Small dense types: lock the layout at compile time; flags in a packed struct.
const Flags = packed struct(u8) { vararg: bool, method: bool, has_close: bool, _: u5 = 0 };
const Proto = struct {
    code_start: u32,
    code_len: u32,
    name: StringId,
    params: u8,
    registers: u8,
    flags: Flags,
};
comptime {
    assert(@sizeOf(Proto) == 16);
    assert(@sizeOf(?NodeIndex) == 8); // optional enum costs a tag: prefer the `.none` sentinel
    assert(@sizeOf(NodeIndex) == 4);
}

// 6. Lifetimes: one arena per run; scratch on the stack with a fixed buffer.
test "arena per lifetime, stack scratch" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (0..3) |_| {
        defer _ = arena.reset(.retain_capacity); // keep the blocks for the next run
        const run = arena.allocator();
        const temp = try run.alloc(u32, 1000);
        @memset(temp, 0);
    }
    var buffer: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buffer);
    const scratch = fba.allocator();
    const line = try scratch.print("{d}", .{42});
    try std.testing.expectEqualStrings("42", line);
}

// 7. Workers: split one job into lanes. Each lane owns a range of input and one result slot
// (padded to a cache line, so lanes do not share a line). No lock; reduce after await.
const lanes_max = 8;
const LaneResult = struct { sum: u64 align(std.atomic.cache_line) };

fn sum_lane(input: []const u32, lane: u32, lane_count: u32, out: *LaneResult) void {
    const per_lane = std.math.divCeil(usize, input.len, lane_count) catch unreachable;
    const start = @min(input.len, lane * per_lane);
    const end = @min(input.len, start + per_lane);
    var sum: u64 = 0;
    for (input[start..end]) |v| sum += v;
    out.sum = sum;
}

fn sum_parallel(io: std.Io, input: []const u32, lane_count: u32) !u64 {
    assert(lane_count > 0);
    assert(lane_count <= lanes_max);
    var results: [lanes_max]LaneResult = undefined;
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    for (0..lane_count) |lane| {
        group.async(io, sum_lane, .{ input, @as(u32, @intCast(lane)), lane_count, &results[lane] });
    }
    try group.await(io);
    var total: u64 = 0;
    for (results[0..lane_count]) |r| total += r.sum;
    return total;
}

test "lanes with Io.Group" {
    var input: [1000]u32 = undefined;
    for (&input, 0..) |*v, i| v.* = @intCast(i);
    try std.testing.expectEqual(499500, try sum_parallel(std.testing.io, &input, 4));
}

// Dynamic split: lanes take chunks from one atomic counter (uneven work per item).
fn take_chunks(input: []const u32, next: *std.atomic.Value(u32), out: *LaneResult) void {
    const chunk = 64;
    var sum: u64 = 0;
    const takes_max = input.len / chunk + 1; // the limit: one lane takes every chunk
    for (0..takes_max) |_| {
        const start = next.fetchAdd(chunk, .monotonic);
        if (start >= input.len) break;
        for (input[start..@min(input.len, start + chunk)]) |v| sum += v;
    }
    out.sum = sum;
}

test "chunks from an atomic counter with threads" {
    var input: [1000]u32 = undefined;
    for (&input, 0..) |*v, i| v.* = @intCast(i);
    var next: std.atomic.Value(u32) = .init(0);
    var results: [4]LaneResult = undefined;
    var threads: [4]std.Thread = undefined;
    for (&threads, &results) |*t, *r| {
        t.* = try std.Thread.spawn(.{}, take_chunks, .{ &input, &next, r });
    }
    for (threads) |t| t.join(); // join is the publication point for `results`
    var total: u64 = 0;
    for (results) |r| total += r.sum;
    try std.testing.expectEqual(499500, total);
}

// 8. Call frames in one array, linked by the parent index (no `parent: *Frame`).
// A frame refers to its function and locals by index; the stack grows without stale links.
const FrameIndex = enum(u32) { none = std.math.maxInt(u32), _ };
const Frame = struct {
    parent: FrameIndex,
    func: u32, // handle/index of the function, not a pointer
    base: u32, // first slot of this frame in the shared slot array
    depth: u16,
};
const CallStack = struct {
    frames: std.MultiArrayList(Frame) = .empty,
    slots: std.ArrayList(u64) = .empty,
    top: FrameIndex = .none,
    const depth_max = 200;

    fn deinit(cs: *CallStack, gpa: Allocator) void {
        cs.frames.deinit(gpa);
        cs.slots.deinit(gpa);
    }
    fn push(cs: *CallStack, gpa: Allocator, func: u32, slot_count: u32) !FrameIndex {
        const depths = cs.frames.items(.depth);
        const depth: u16 = if (cs.top == .none) 0 else depths[@backingInt(cs.top)] + 1;
        if (depth >= depth_max) return error.StackOverflow;
        const base: u32 = @intCast(cs.slots.items.len);
        try cs.slots.appendNTimes(gpa, 0, slot_count);
        const frame: Frame = .{ .parent = cs.top, .func = func, .base = base, .depth = depth };
        try cs.frames.append(gpa, frame);
        cs.top = @fromBackingInt(@as(u32, @intCast(cs.frames.len - 1)));
        return cs.top;
    }
    fn pop(cs: *CallStack) void {
        assert(cs.top != .none);
        const index = @backingInt(cs.top);
        assert(index == cs.frames.len - 1); // frames pop in LIFO order
        cs.slots.shrinkRetainingCapacity(cs.frames.items(.base)[index]);
        cs.top = cs.frames.items(.parent)[index];
        cs.frames.shrinkRetainingCapacity(index);
    }
};

test "frames in one array, linked by parent index" {
    const gpa = std.testing.allocator;
    var cs: CallStack = .{};
    defer cs.deinit(gpa);
    const outer = try cs.push(gpa, 7, 3);
    const inner = try cs.push(gpa, 8, 2);
    try std.testing.expectEqual(outer, cs.frames.items(.parent)[@backingInt(inner)]);
    cs.pop();
    try std.testing.expectEqual(outer, cs.top);
    try std.testing.expectEqual(3, cs.slots.items.len);
    cs.pop();
    try std.testing.expectEqual(FrameIndex.none, cs.top);
}

// 9. Count allocations, live bytes and the peak separately from time. Wrap any allocator.
const CountingAllocator = struct {
    const Alignment = std.mem.Alignment;

    child: Allocator,
    alloc_count: u64 = 0,
    bytes_live: usize = 0,
    bytes_peak: usize = 0,

    fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn grew(self: *CountingAllocator, len_old: usize, len_new: usize) void {
        self.bytes_live = self.bytes_live - len_old + len_new;
        self.bytes_peak = @max(self.bytes_peak, self.bytes_live);
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.alloc_count += 1;
        self.grew(0, len);
        return ptr;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(memory, alignment, len, ra)) return false;
        self.grew(memory.len, len);
        return true;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const ptr = self.child.rawRemap(memory, alignment, len, ra) orelse return null;
        self.grew(memory.len, len);
        return ptr;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.bytes_live -= memory.len;
        self.child.rawFree(memory, alignment, ra);
    }
};

test "counting allocator" {
    var counting: CountingAllocator = .{ .child = std.testing.allocator };
    const gpa = counting.allocator();
    const buffer = try gpa.alloc(u8, 100);
    gpa.free(buffer);
    try std.testing.expectEqual(1, counting.alloc_count);
    try std.testing.expectEqual(100, counting.bytes_peak);
    try std.testing.expectEqual(0, counting.bytes_live);
}

// 10. Scratch memory. A FixedBufferAllocator has a public `end_index`: save it and restore it
// to release everything allocated after the mark (LIFO). BufferFirstAllocator replaces the
// removed `std.heap.stackFallback`: the stack buffer first, then the fallback.
test "scratch: marker, buffer first, arena limit" {
    var storage: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&storage);
    const scratch = fba.allocator();
    _ = try scratch.alloc(u8, 16);
    {
        const mark = fba.end_index;
        defer fba.end_index = mark;
        _ = try scratch.alloc(u8, 100);
    }
    try std.testing.expectEqual(16, fba.end_index);

    var small: [64]u8 = undefined;
    var buffer_first: std.heap.BufferFirstAllocator = .init(&small, std.testing.allocator);
    const gpa = buffer_first.allocator();
    const on_stack = try gpa.alloc(u8, 16);
    defer gpa.free(on_stack);
    const on_heap = try gpa.alloc(u8, 1024);
    defer gpa.free(on_heap);
    try std.testing.expect(buffer_first.fixed_buffer_allocator.ownsSlice(on_stack));
    try std.testing.expect(!buffer_first.fixed_buffer_allocator.ownsSlice(on_heap));

    // One large run must not pin its memory forever: cap what `reset` keeps.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    _ = try arena.allocator().alloc(u8, 1 << 20);
    try std.testing.expect(arena.queryCapacity() >= 1 << 20);
    try std.testing.expect(arena.reset(.{ .retain_with_limit = 4096 }));
    try std.testing.expect(arena.queryCapacity() <= 4096);

    // Outside `main` (which has `init.gpa`): SafeAllocator replaces the deprecated
    // DebugAllocator. `deinit` returns the number of leaks.
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const checked = safe.allocator();
    checked.free(try checked.alloc(u8, 32));
    try std.testing.expectEqual(0, safe.deinit());
}

// 11. An arena or fixed buffer grows only its most recent allocation in place. Two lists that
// grow in turns copy on every growth and leave the old blocks dead until the reset.
test "in-place growth only for the last allocation" {
    var storage: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&storage);
    const arena = fba.allocator();
    var list: std.ArrayList(u8) = .empty;
    try list.ensureTotalCapacityPrecise(arena, 8);
    const first = list.items.ptr;
    try list.ensureTotalCapacityPrecise(arena, 64); // still the last allocation: same address
    try std.testing.expect(list.items.ptr == first);
    _ = try arena.alloc(u8, 1); // another allocation in between
    try list.ensureTotalCapacityPrecise(arena, 128); // must move; the old 64 bytes stay dead
    try std.testing.expect(list.items.ptr != first);
}

// 12. Bounded containers: a fixed buffer with an error at the limit, a reserve before a loop
// that then cannot fail, and a pointer lock that turns a stale pointer into an assertion.
test "bounded list, reserve, pointer lock" {
    var buffer: [2]u32 = undefined;
    var bounded: std.ArrayList(u32) = .initBuffer(&buffer);
    try bounded.appendBounded(1);
    try bounded.appendBounded(2);
    try std.testing.expectError(error.OutOfMemory, bounded.appendBounded(3));

    const gpa = std.testing.allocator;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    try list.ensureUnusedCapacity(gpa, 100); // the only fail point
    for (0..100) |i| list.appendAssumeCapacity(@intCast(i));
    list.lockPointers(); // a growth while locked asserts in safe builds
    const first = &list.items[0];
    first.* += 1;
    list.unlockPointers();
    list.clearRetainingCapacity();
    try std.testing.expect(list.capacity >= 100);
}

// 13. One block with typed offsets. The grid is one allocation: rows, then cells. Members are
// offsets from the base, so a clone is one @memcpy and nothing inside points at the old block.
// The layout is a pure function of the capacity. All-zero bytes are the empty state.
const Cell = packed struct(u64) {
    codepoint: u21 = 0,
    style_id: u16 = 0,
    wide: bool = false,
    has_extra: bool = false, // rare data lives in a side table keyed by the cell index
    _padding: u25 = 0, // stays zero, so equality and hashing work on the raw integer

    fn is_empty(cell: Cell) bool {
        return @as(u64, @bitCast(cell)) == 0;
    }
};
const GridRow = packed struct(u32) {
    /// Summary flag: true when a cell of the row may have a style. A false positive only costs
    /// time; a false negative is a bug, so a slow check verifies it in debug.
    styled: bool = false,
    wrap: bool = false,
    _padding: u30 = 0,
};
comptime {
    assert(@sizeOf(Cell) == 8);
    assert(@as(u64, @bitCast(Cell{})) == 0); // the default value is all zero bits
    assert(@as(u32, @bitCast(GridRow{})) == 0);
}

fn Offset(comptime T: type) type {
    return enum(u32) {
        _,
        fn slice(offset: @This(), base: []align(Grid.block_align) u8, count: u32) []T {
            const start: u32 = @backingInt(offset);
            assert(start % @alignOf(T) == 0);
            assert(start + count * @sizeOf(T) <= base.len);
            const size = count * @sizeOf(T);
            const bytes: []align(@alignOf(T)) u8 = @alignCast(base[start..][0..size]);
            return @ptrCast(bytes);
        }
    };
}

const Grid = struct {
    memory: []align(block_align) u8,
    rows: Offset(GridRow),
    cells: Offset(Cell),
    columns: u32,
    row_count: u32,

    const block_align = 64; // the hot array starts on a cache line
    const Layout = struct { rows_start: u32, cells_start: u32, size: u32 };

    fn layout(columns: u32, row_count: u32) Layout {
        const rows_start: u32 = 0;
        const rows_end = rows_start + row_count * @sizeOf(GridRow);
        const cells_start = std.mem.alignForward(u32, rows_end, block_align);
        const cells_end = cells_start + columns * row_count * @sizeOf(Cell);
        return .{
            .rows_start = rows_start,
            .cells_start = cells_start,
            .size = std.mem.alignForward(u32, cells_end, block_align),
        };
    }
    fn init(gpa: Allocator, columns: u32, row_count: u32) !Grid {
        const l = layout(columns, row_count);
        const memory = try gpa.alignedAlloc(u8, .fromByteUnits(block_align), l.size);
        @memset(memory, 0); // zero is empty: no per-member init
        return .{
            .memory = memory,
            .rows = @fromBackingInt(l.rows_start),
            .cells = @fromBackingInt(l.cells_start),
            .columns = columns,
            .row_count = row_count,
        };
    }
    fn deinit(grid: *Grid, gpa: Allocator) void {
        gpa.free(grid.memory);
    }
    fn clone(grid: *const Grid, gpa: Allocator) !Grid {
        var copy = grid.*;
        copy.memory = try gpa.alignedAlloc(u8, .fromByteUnits(block_align), grid.memory.len);
        @memcpy(copy.memory, grid.memory); // offsets stay valid in the new block
        return copy;
    }
    fn row_cells(grid: *const Grid, y: u32) []Cell {
        assert(y < grid.row_count);
        const all = grid.cells.slice(grid.memory, grid.columns * grid.row_count);
        return all[y * grid.columns ..][0..grid.columns];
    }
    fn row(grid: *const Grid, y: u32) *GridRow {
        assert(y < grid.row_count);
        return &grid.rows.slice(grid.memory, grid.row_count)[y];
    }
    fn write(grid: *Grid, x: u32, y: u32, cell: Cell) void {
        grid.row_cells(y)[x] = cell;
        if (cell.style_id != 0) grid.row(y).styled = true; // set often, clear rarely
    }
    /// Clear a row. The summary flag selects the fast path: one fill, no per-cell work.
    fn clear_row(grid: *Grid, y: u32) void {
        const cells = grid.row_cells(y);
        if (grid.row(y).styled) {
            for (cells) |*cell| cell.* = .{}; // slow path: release styles here
            grid.row(y).styled = false;
        } else {
            if (std.debug.runtime_safety) for (cells) |cell| assert(cell.style_id == 0);
            @memset(@as([]u64, @ptrCast(cells)), 0);
        }
    }
};

/// 14. A cached pointer is allowed here: the block never grows or moves, one owner holds the
/// cursor, and every move goes through `set`. The assert states the invariant.
const Cursor = struct {
    x: u32,
    y: u32,
    cell: *Cell,

    fn set(cursor: *Cursor, grid: *const Grid, x: u32, y: u32) void {
        cursor.* = .{ .x = x, .y = y, .cell = &grid.row_cells(y)[x] };
    }
    fn right(cursor: *Cursor, grid: *const Grid) void {
        assert(cursor.x + 1 < grid.columns);
        cursor.x += 1;
        cursor.cell = &@as([*]Cell, @ptrCast(cursor.cell))[1]; // step, no index arithmetic
        assert(cursor.cell == &grid.row_cells(cursor.y)[cursor.x]);
    }
};

test "one block, offsets, zero is empty, summary flag, cached cell" {
    const gpa = std.testing.allocator;
    var grid: Grid = try .init(gpa, 80, 24);
    defer grid.deinit(gpa);
    try std.testing.expect(grid.row_cells(23)[79].is_empty());

    grid.write(3, 1, .{ .codepoint = 'a', .style_id = 7 });
    try std.testing.expect(grid.row(1).styled);

    var copy = try grid.clone(gpa);
    defer copy.deinit(gpa);
    try std.testing.expectEqual('a', copy.row_cells(1)[3].codepoint);

    var cursor: Cursor = undefined;
    cursor.set(&grid, 2, 1);
    cursor.right(&grid);
    try std.testing.expectEqual(7, cursor.cell.style_id);

    grid.clear_row(1);
    try std.testing.expect(grid.row_cells(1)[3].is_empty());
    try std.testing.expect(!grid.row(1).styled);
    try std.testing.expect(!copy.row_cells(1)[3].is_empty()); // the clone owns its bytes
}

// 15. Batching: the control plane checks the whole batch once; the data plane is then a tight
// loop with no failure path, so a rejected batch leaves no partial result.
const Write = struct { slot: u32, value: u64 };
fn apply_writes(slots: []u64, writes: []const Write) error{InvalidSlot}!void {
    for (writes) |w| { // control plane: validate everything first
        if (w.slot >= slots.len) return error.InvalidSlot;
    }
    for (writes) |w| { // data plane: cannot fail
        assert(w.slot < slots.len);
        slots[w.slot] = w.value;
    }
}

test "batch: validate once, then apply" {
    var slots = [_]u64{ 0, 0, 0 };
    try apply_writes(&slots, &.{ .{ .slot = 0, .value = 6 }, .{ .slot = 1, .value = 4 } });
    try std.testing.expectEqualSlices(u64, &.{ 6, 4, 0 }, &slots);
    try std.testing.expectError(error.InvalidSlot, apply_writes(&slots, &.{
        .{ .slot = 2, .value = 1 },
        .{ .slot = 9, .value = 1 },
    }));
    try std.testing.expectEqualSlices(u64, &.{ 6, 4, 0 }, &slots); // nothing applied
}

// 16. Timing: a monotonic clock, an input that changes per repetition and a sink. Without the
// changing input LLVM hoists a pure call out of the repeat loop and the loop measures nothing.
noinline fn checksum(items: []const u32) u32 {
    var total: u32 = 0;
    for (items) |v| total +%= v;
    return total;
}

test "timing loop that the optimizer cannot remove" {
    const io = std.testing.io;
    var items: [256]u32 = @splat(1);
    const start = std.Io.Timestamp.now(io, .awake); // .awake is monotonic; .real can jump
    var last: u32 = 0;
    for (0..100) |repetition| {
        items[0] = @truncate(repetition);
        last = checksum(&items);
        std.mem.doNotOptimizeAway(last);
    }
    const elapsed_ns = start.untilNow(io, .awake).toNanoseconds();
    try std.testing.expect(elapsed_ns >= 0);
    try std.testing.expectEqual(255 + 99, last);
}

// 17. Dense iteration and small sets: an array hash map keeps keys and values in arrays;
// `EnumSet` and `bit_set.Static` are sets in a few machine words.
test "array hash map and bit sets" {
    const gpa = std.testing.allocator;
    var map: std.array_hash_map.Auto(u32, u32) = .empty;
    defer map.deinit(gpa);
    try map.ensureTotalCapacity(gpa, 2);
    map.putAssumeCapacity(1, 10);
    map.putAssumeCapacity(2, 20);
    var total: u32 = 0;
    for (map.values()) |v| total += v; // linear scan in insertion order
    try std.testing.expectEqual(30, total);

    const Permission = enum { read, write, execute };
    var permissions: std.EnumSet(Permission) = .empty;
    permissions.insert(.read);
    try std.testing.expect(permissions.contains(.read));
    try std.testing.expect(!permissions.contains(.write));
    var bits: std.bit_set.Static(100) = .empty;
    bits.set(99);
    try std.testing.expectEqual(99, bits.findFirstSet());
}

// 18. Variant data is a tagged union: the switch is exhaustive, and a value takes the largest
// payload plus the tag, not the sum of the fields of every variant. MultiArrayList keeps the
// tags and the payloads in separate arrays.
const Token = union(enum) {
    number: u64,
    word: struct { start: u32, len: u32 },
    end,
};

const TokenFields = struct { // the same data with one field per variant
    kind: std.meta.Tag(Token),
    number: u64,
    word_start: u32,
    word_len: u32,
};

comptime {
    std.debug.assert(@sizeOf(Token) == 16);
    std.debug.assert(@sizeOf(TokenFields) == 24);
}

fn token_width(token: Token) u32 {
    return switch (token) {
        .number => 8,
        .word => |word| word.len,
        .end => 0,
    };
}

test "tagged union: exhaustive switch, small values, split storage" {
    const gpa = std.testing.allocator;
    var tokens: std.MultiArrayList(Token) = .empty;
    defer tokens.deinit(gpa);
    try tokens.append(gpa, .{ .number = 7 });
    try tokens.append(gpa, .{ .word = .{ .start = 0, .len = 3 } });
    try tokens.append(gpa, .end);
    const tags = tokens.items(.tags); // one byte per item: a scan by kind reads only this
    try std.testing.expectEqual(.word, tags[1]);
    var width: u32 = 0;
    for (0..tokens.len) |index| width += token_width(tokens.get(index));
    try std.testing.expectEqual(11, width);
}
