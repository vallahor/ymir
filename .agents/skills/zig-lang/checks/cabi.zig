//! Compile-verified examples for references/c-abi.md (Zig 0.17.1).
//! Run: zig test checks/cabi.zig
//! The functions are tested through their C signatures; nothing here is called from C.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

// 1. One result enum for the whole API: zero is success, errors are negative, and a Zig error
// never crosses the boundary.
pub const Result = enum(c_int) {
    success = 0,
    out_of_memory = -1,
    invalid_value = -2,
    out_of_space = -3,
    unsupported = -4,
};

// 2. Enums from C are data from outside: any integer can arrive. Convert with a check; never
// `@fromBackingInt` on the raw value (an unnamed tag is illegal behavior, also in safe builds
// when the switch has no `_` arm).
pub const Mode = enum(c_int) { plain = 0, wrapped = 1 };

fn enum_from_c(comptime E: type, raw: c_int) ?E {
    return std.enums.fromInt(E, raw);
}

// 3. Sized struct: the first field is `size`, set by the caller to its `sizeof`. The library
// then knows which fields the caller has, so new fields at the end do not break old callers.
pub const Options = extern struct {
    size: usize = @sizeOf(Options),
    columns: u32 = 0,
    mode: c_int = 0,
    /// Added in a later version. Old callers pass a smaller `size`; the default is zero.
    scrollback: u32 = 0,

    /// The last field of the first released layout.
    pub const sized_base = "mode";
};

fn sized_base_end(comptime T: type) usize {
    return @offsetOf(T, T.sized_base) + @sizeOf(@FieldType(T, T.sized_base));
}

/// Call before any other field is read. An input that is larger than our struct comes from a
/// newer caller: accept it only when the extra bytes are zero (zero means "default").
fn sized_check(comptime T: type, ptr: *const T) bool {
    const size = ptr.size;
    if (size < sized_base_end(T)) return false;
    if (size > @sizeOf(T)) {
        const bytes: [*]const u8 = @ptrCast(ptr);
        for (bytes[@sizeOf(T)..size]) |byte| {
            if (byte != 0) return false;
        }
    }
    return true;
}

/// Read one field, or its zero default when the caller's struct is too small to have it.
/// Never copy the whole struct: the caller's memory may end before ours.
fn sized_field(comptime T: type, ptr: *const T, comptime name: []const u8) @FieldType(T, name) {
    const end = @offsetOf(T, name) + @sizeOf(@FieldType(T, name));
    if (ptr.size < end) return std.mem.zeroes(@FieldType(T, name));
    return @field(ptr, name);
}

// 4. An opaque handle and the shape of every exported function: C calling convention,
// pointers from C are optional and checked first, the result comes back through an out
// pointer, the return value is a `Result`.
const Grid = struct {
    gpa: Allocator,
    cells: []u32,
    columns: u32,
    mode: Mode,
    scrollback: u32,
};
pub const GridHandle = ?*Grid;

pub fn grid_new(options: ?*const Options, out: ?*GridHandle) callconv(.c) Result {
    const result = out orelse return .invalid_value;
    result.* = null; // defined output on every failure
    const opts = options orelse return .invalid_value;
    if (!sized_check(Options, opts)) return .invalid_value;
    const columns = sized_field(Options, opts, "columns");
    if (columns == 0) return .invalid_value;
    const mode = enum_from_c(Mode, sized_field(Options, opts, "mode")) orelse return .invalid_value;

    const gpa = if (builtin.is_test) std.testing.allocator else std.heap.smp_allocator;
    const grid = gpa.create(Grid) catch return .out_of_memory; // one object per C handle
    const cells = gpa.alloc(u32, columns) catch {
        gpa.destroy(grid);
        return .out_of_memory;
    };
    @memset(cells, 0);
    grid.* = .{
        .gpa = gpa,
        .cells = cells,
        .columns = columns,
        .mode = mode,
        .scrollback = sized_field(Options, opts, "scrollback"),
    };
    result.* = grid;
    return .success;
}

pub fn grid_free(handle: GridHandle) callconv(.c) void {
    const grid = handle orelse return; // free(NULL) is a no-op, as in C
    const gpa = grid.gpa;
    gpa.free(grid.cells);
    gpa.destroy(grid);
}

// 5. Variable-size output: the caller passes a buffer and its capacity; the needed length is
// always written, so a call with a null buffer is the size query.
pub fn grid_title(
    handle: GridHandle,
    buffer: ?[*]u8,
    capacity: usize,
    out_len: ?*usize,
) callconv(.c) Result {
    const grid = handle orelse return .invalid_value;
    const len_ptr = out_len orelse return .invalid_value;
    var storage: [32]u8 = undefined;
    // Cannot fail: "grid " + at most 10 digits + " " + the longest tag name fits 32 bytes.
    const title = std.mem.print(&storage, "grid {d} {t}", .{ grid.columns, grid.mode }) catch
        unreachable;
    len_ptr.* = title.len;
    const target = buffer orelse return .out_of_space;
    if (capacity < title.len) return .out_of_space;
    @memcpy(target[0..title.len], title);
    return .success;
}

// 6. Export in one place, only when this file is the root of the artifact. A Zig consumer
// that imports the module then gets no C symbols injected into its binary.
comptime {
    if (@import("root") == @This()) {
        @export(&grid_new, .{ .name = "demo_grid_new" });
        @export(&grid_free, .{ .name = "demo_grid_free" });
        @export(&grid_title, .{ .name = "demo_grid_title" });
    }
}

// 7. Lock the ABI in tests: sizes, offsets and enum values are part of the contract.
test "abi layout is locked" {
    try std.testing.expectEqual(0, @offsetOf(Options, "size"));
    try std.testing.expectEqual(@sizeOf(usize) + 8, sized_base_end(Options));
    // A new field starts at the end of the previous layout, never in its tail padding.
    try std.testing.expectEqual(sized_base_end(Options), @offsetOf(Options, "scrollback"));
    try std.testing.expectEqual(-3, @backingInt(Result.out_of_space));
    try std.testing.expectEqual(null, enum_from_c(Mode, 7));
}

test "new, query, free through the C signatures" {
    var handle: GridHandle = null;
    try std.testing.expectEqual(Result.invalid_value, grid_new(null, &handle));
    const mode_bad: Options = .{ .columns = 80, .mode = 9 };
    try std.testing.expectEqual(Result.invalid_value, grid_new(&mode_bad, &handle));
    try std.testing.expectEqual(Result.success, grid_new(&.{ .columns = 80, .mode = 1 }, &handle));
    defer grid_free(handle);

    var len: usize = 0;
    // A null buffer is the size query.
    try std.testing.expectEqual(Result.out_of_space, grid_title(handle, null, 0, &len));
    var buffer: [32]u8 = undefined;
    try std.testing.expect(len <= buffer.len);
    try std.testing.expectEqual(Result.success, grid_title(handle, &buffer, buffer.len, &len));
    try std.testing.expectEqualStrings("grid 80 wrapped", buffer[0..len]);
}

test "sized struct: old caller, newer caller" {
    // An old caller compiled before `scrollback` existed: `size` ends after `mode`.
    var old: Options = .{ .columns = 10, .scrollback = 999 };
    old.size = sized_base_end(Options);
    try std.testing.expect(sized_check(Options, &old));
    try std.testing.expectEqual(0, sized_field(Options, &old, "scrollback")); // not read

    // A newer caller with one more field: accepted only while the unknown bytes are zero.
    const Newer = extern struct { base: Options, future: u64 };
    var newer: Newer = .{ .base = .{ .columns = 10 }, .future = 0 };
    newer.base.size = @sizeOf(Newer);
    try std.testing.expect(sized_check(Options, &newer.base));
    newer.future = 1;
    try std.testing.expect(!sized_check(Options, &newer.base));

    var short: Options = .{};
    short.size = 4;
    try std.testing.expect(!sized_check(Options, &short));
}
