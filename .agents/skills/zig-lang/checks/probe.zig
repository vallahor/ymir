//! Compile-verified examples for SKILL.md and references/build-test.md (Zig 0.17.1).
//! Run: zig test checks/probe.zig
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

// Containers: unmanaged, allocator per call, .empty decl literal. The managed hash map is
// supported and is not deprecated; new code uses the unmanaged form.
test "array list and hash map" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 1);
    try list.appendSlice(gpa, &.{ 2, 3 });
    try std.testing.expectEqual(3, list.items.len);

    var map: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer map.deinit(gpa);
    try map.put(gpa, 7, 70);
    const gop = try map.getOrPut(gpa, 8);
    if (!gop.found_existing) gop.value_ptr.* = 80;
    try std.testing.expectEqual(70, map.get(7));

    var names: std.StringHashMapUnmanaged(u32) = .empty;
    defer names.deinit(gpa);
    try names.put(gpa, "a", 1);

    var managed = std.AutoHashMap(u32, u32).init(gpa); // it stores the allocator
    defer managed.deinit();
    try managed.put(7, 70);
    try std.testing.expectEqual(70, managed.get(7));

    var buffer: [4]u8 = undefined;
    var fixed: std.ArrayList(u8) = .initBuffer(&buffer);
    fixed.appendAssumeCapacity('x');
    try std.testing.expectEqualStrings("x", fixed.items);
}

const Node = struct { kind: Kind, a: u32, b: u32 };
const Kind = enum(u8) { add, sub };

test "multi array list" {
    const gpa = std.testing.allocator;
    var nodes: std.MultiArrayList(Node) = .empty;
    defer nodes.deinit(gpa);
    try nodes.append(gpa, .{ .kind = .add, .a = 1, .b = 2 });
    const kinds = nodes.items(.kind);
    try std.testing.expectEqual(Kind.add, kinds[0]);
    const slice = nodes.slice();
    try std.testing.expectEqual(2, slice.items(.b)[0]);
}

// Format method: "{f}".
const Point = struct {
    x: i32,
    y: i32,
    pub fn format(p: Point, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("({d},{d})", .{ p.x, p.y });
    }
};

test "writers" {
    const gpa = std.testing.allocator;
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const point: Point = .{ .x = 1, .y = 2 };
    try w.print("{f} {s} {d} {x} {any}", .{ point, "s", 42, 255, @as(?u8, null) });
    try std.testing.expectEqualStrings("(1,2) s 42 ff null", w.buffered());

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try aw.writer.print("{d}", .{7});
    try std.testing.expectEqualStrings("7", aw.written());

    const s = try gpa.print("{d}-{s}", .{ 1, "a" });
    defer gpa.free(s);
    var small: [8]u8 = undefined;
    _ = try std.mem.print(&small, "{d}", .{5});
    try std.testing.expectFmt("(3,4)", "{f}", .{Point{ .x = 3, .y = 4 }});

    var r: std.Io.Reader = .fixed("a\nb\n");
    const line = try r.takeDelimiterExclusive('\n');
    try std.testing.expectEqualStrings("a", line);
}

// Enums and reflection (0.17 names).
test "enums and reflection" {
    const k: Kind = .sub;
    const raw: u8 = @backingInt(k);
    const back: Kind = @fromBackingInt(raw);
    try std.testing.expectEqual(Kind.sub, back);
    const info = @typeInfo(Kind).@"enum";
    try std.testing.expectEqualStrings("add", info.field_names[0]);
    const sinfo = @typeInfo(Node).@"struct";
    try std.testing.expectEqual(3, sinfo.field_names.len);
    try std.testing.expectEqualStrings("sub", @tagName(k));
    const U12 = @Int(.unsigned, 12);
    try std.testing.expectEqual(12, @bitSizeOf(U12));
    try std.testing.expectEqual(u32, @FieldType(Node, "a"));
}

// Labeled switch: threaded dispatch for interpreters.
const Op = enum(u8) { push, add, halt };
fn run(code: []const Op) u32 {
    var pc: u32 = 0;
    var acc: u32 = 0;
    dispatch: switch (code[pc]) {
        .push => {
            acc += 1;
            pc += 1;
            continue :dispatch code[pc];
        },
        .add => {
            acc *= 2;
            pc += 1;
            continue :dispatch code[pc];
        },
        .halt => {},
    }
    return acc;
}

test "labeled switch" {
    try std.testing.expectEqual(4, run(&.{ .push, .push, .add, .halt }));
}

test "casts, loops, mem" {
    const n: usize = 300;
    const small: u16 = @intCast(n);
    const f: f64 = @floatFromInt(small);
    const t: i32 = @intFromFloat(f);
    try std.testing.expectEqual(300, t);
    const items = [_]u8{ 'a', 'b', 'c' };
    for (items, 0..) |c, i| assert(c == items[i]);
    for (0..3) |i| assert(i < 3);
    try std.testing.expectEqual(1, std.mem.find(u8, "abc", "bc"));
    try std.testing.expectEqual(2, std.mem.findScalar(u8, "abc", 'c'));
    try std.testing.expect(std.mem.startsWith(u8, "abc", "ab"));
    var it = std.mem.splitScalar(u8, "a,b", ',');
    try std.testing.expectEqualStrings("a", it.next().?);
    var nums = [_]u32{ 3, 1, 2 };
    std.mem.sort(u32, &nums, {}, std.sort.asc(u32));
    try std.testing.expectEqual(1, nums[0]);
    const v: @Vector(4, u32) = @splat(2);
    try std.testing.expectEqual(8, @reduce(.Add, v));
}

const ParseError = error{ Empty, TooLong } || Allocator.Error;
fn dup_nonempty(gpa: Allocator, text: []const u8) ParseError![]u8 {
    if (text.len == 0) return error.Empty;
    if (text.len > 16) return error.TooLong;
    const copy = try gpa.alloc(u8, text.len);
    errdefer gpa.free(copy);
    @memcpy(copy, text);
    return copy;
}

test "errors" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.Empty, dup_nonempty(gpa, ""));
    const r = dup_nonempty(gpa, "x") catch |err| switch (err) {
        error.Empty, error.TooLong => unreachable,
        error.OutOfMemory => return err,
    };
    defer gpa.free(r);
}

fn build_list(gpa: Allocator, n: u32) !void {
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    for (0..n) |i| try list.append(gpa, @intCast(i));
    const owned = try gpa.dupe(u32, list.items);
    gpa.free(owned);
}

test "all allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, build_list, .{@as(u32, 20)});
}

test "arena" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try a.alloc(u8, 100);
    _ = arena.reset(.retain_capacity);
}

test "io: clock, mutex, file" {
    const io = std.testing.io;
    const t0 = std.Io.Timestamp.now(io, .awake);
    var m: std.Io.Mutex = .init;
    try m.lock(io);
    m.unlock(io);
    const elapsed = t0.untilNow(io, .awake);
    try std.testing.expect(elapsed.toNanoseconds() >= 0);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "hi" });
    const data = try tmp.dir.readFileAlloc(io, "f.txt", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("hi", data);
}

fn add_one(x: *u32) void {
    x.* += 1;
}

test "thread" {
    var x: u32 = 0;
    const th = try std.Thread.spawn(.{}, add_one, .{&x});
    th.join();
    try std.testing.expectEqual(1, x);
}

comptime {
    assert(@sizeOf(Node) == 12);
}

// Fuzz test: `zig build test --fuzz` feeds `smith`; a plain test run executes it once.
fn fuzz_find(_: void, smith: *std.testing.Smith) anyerror!void {
    var buffer: [64]u8 = undefined;
    const len = smith.slice(&buffer);
    const found = std.mem.findScalar(u8, buffer[0..len], 0);
    if (found) |index| try std.testing.expectEqual(0, buffer[index]);
}

test "fuzz" {
    try std.testing.fuzz({}, fuzz_find, .{});
}

test "io sleep, random, branchHint (SKILL.md table rows)" {
    const io = std.testing.io;
    try io.sleep(.fromMilliseconds(1), .awake);
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    try io.randomSecure(&bytes);
    _ = std.Io.net;
    if (bytes.len == 0) {
        @branchHint(.cold);
    }
}

test "find, path per OS form, @Tuple, @splat for `**` (SKILL.md table rows)" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(4, std.mem.findLast(u8, "ab ab", "b"));
    try std.testing.expectEqual(3, std.mem.findPos(u8, "ab ab", 1, "ab"));
    try std.testing.expectEqual(2, std.mem.findAny(u8, "ab ab", " ,"));
    const posix = try std.fs.path.resolveAllocPosix(gpa, &.{ "/a/b", "../c" });
    defer gpa.free(posix);
    try std.testing.expectEqualStrings("/a/c", posix);
    const windows = try std.fs.path.resolveAllocWindows(gpa, &.{ "C:\\a\\b", "..\\c" });
    defer gpa.free(windows);
    try std.testing.expectEqualStrings("C:\\a\\c", windows);
    try std.testing.expect(std.fs.path.isAbsoluteWindows("C:\\a"));
    try std.testing.expectEqualStrings("/a", std.fs.path.dirnamePosix("/a/b").?);
    const Pair = @Tuple(&.{ u8, bool });
    const pair: Pair = .{ 1, true };
    try std.testing.expect(pair[1]);
    const zeros: [4]u8 = @splat(0); // `[_]u8{0} ** 4` is a compile error: `**` is removed
    try std.testing.expectEqualStrings("\x00\x00\x00\x00", &zeros);
    _ = std.Io.Dir.cwd();
}
