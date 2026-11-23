//! Compile-verified examples for references/style-safety.md (Zig 0.17.1).
//! Run: zig test checks/style.zig
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

// 1. Compile-time assertions: relations between constants and the size of wire structs.
// They fail the build, before any test runs.
const batch_max = 8192;
const pipeline_max = 256;
const Header = extern struct { checksum: u128, size: u32, command: u8, reserved: [11]u8 };
comptime {
    assert(pipeline_max <= batch_max);
    assert(batch_max % pipeline_max == 0);
    assert(@sizeOf(Header) == 32);
    assert(@sizeOf(Header) == @sizeOf(u128) + @sizeOf(u32) + 1 + 11); // no hidden padding
}

// 2. Pair assertions: the writer and the reader check the same property. A programmer error
// is an assert (crash). A fault of the outside world (a short buffer from disk or network)
// is an error value. The tail of the record is zeroed so no old bytes leak (buffer bleed).
const body_size_max = 60;
const Record = struct { size: u32, body: [body_size_max]u8 };

fn record_write(buffer: []u8, record: *const Record) usize {
    assert(record.size <= body_size_max); // pair, side 1: before the bytes leave
    assert(buffer.len >= 4 + record.size);
    std.mem.writeInt(u32, buffer[0..4], record.size, .little);
    @memcpy(buffer[4..][0..record.size], record.body[0..record.size]);
    return 4 + record.size;
}

fn record_read(buffer: []const u8) error{ Truncated, Corrupt }!Record {
    if (buffer.len < 4) return error.Truncated; // operating error: the input is not ours
    const size = std.mem.readInt(u32, buffer[0..4], .little);
    if (size > body_size_max) return error.Corrupt; // pair, side 2: right after they arrive
    if (buffer.len < 4 + size) return error.Truncated;
    var record: Record = .{ .size = size, .body = @splat(0) };
    @memcpy(record.body[0..size], buffer[4..][0..size]);
    assert(record.size <= body_size_max);
    return record;
}

test "pair assertions, error for outside faults" {
    var buffer: [64]u8 = undefined;
    var record: Record = .{ .size = 3, .body = @splat(0) };
    @memcpy(record.body[0..3], "abc");
    const written = record_write(&buffer, &record);
    const back = try record_read(buffer[0..written]);
    try std.testing.expectEqualSlices(u8, "abc", back.body[0..back.size]);
    try std.testing.expectError(error.Truncated, record_read(buffer[0..2])); // negative space
    std.mem.writeInt(u32, buffer[0..4], 61, .little);
    try std.testing.expectError(error.Corrupt, record_read(&buffer)); // first invalid value
}

// 3. index, count and size are different things; the name carries the unit, the qualifier
// comes last (`latency_ms_max`), and the conversion is one explicit function.
const entry_size = 24;
fn index_to_count(index: u32) u32 {
    return index + 1; // 0-based index of the last item to a count
}
fn count_to_size(count: u32) u64 {
    return @as(u64, count) * entry_size; // widen before the multiply
}

test "index, count, size" {
    const index_last: u32 = 9;
    const count = index_to_count(index_last);
    try std.testing.expectEqual(10, count);
    try std.testing.expectEqual(240, count_to_size(count));
}

// 4. Control flow: positive conditions, an implication as `if (a) assert(b)`, one condition
// per branch level, and the negative space asserted in the `else`.
fn classify(index: u32, count: u32, ready: bool) u8 {
    assert(count > 0);
    if (ready) assert(count < 1000);
    if (index < count) {
        if (ready) {
            return 1;
        } else {
            return 2;
        }
    } else {
        assert(index >= count);
        return 3;
    }
}

test "classify" {
    try std.testing.expectEqual(1, classify(1, 2, true));
    try std.testing.expectEqual(2, classify(1, 2, false));
    try std.testing.expectEqual(3, classify(2, 2, false));
}

// 5. Division states its rounding.
test "division intent" {
    try std.testing.expectEqual(4, @divExact(@as(u32, 12), 3));
    try std.testing.expectEqual(3, @divFloor(@as(u32, 10), 3));
    try std.testing.expectEqual(4, try std.math.divCeil(u32, 10, 3));
}

// 6. Bounds. A loop over untrusted links has an asserted limit. Tree work uses an explicit
// stack with a fixed capacity: the depth is data, and the limit is an error, not a stack
// overflow. Recursion is the exception (6b): only with a depth argument and the same limit.
const depth_max = 64;
const TreeNode = struct { value: u32, left: u32, right: u32 };
const node_none = std.math.maxInt(u32);

fn tree_sum(nodes: []const TreeNode, root: u32) error{TooDeep}!u64 {
    var stack_buffer: [depth_max]u32 = undefined;
    var stack: std.ArrayList(u32) = .initBuffer(&stack_buffer);
    stack.appendAssumeCapacity(root);
    var total: u64 = 0;
    var visited: u32 = 0;
    while (stack.pop()) |index| : (visited += 1) {
        assert(visited < nodes.len); // each node once: the loop is bounded by the input
        const node = nodes[index];
        total += node.value;
        if (node.left != node_none) stack.appendBounded(node.left) catch return error.TooDeep;
        if (node.right != node_none) stack.appendBounded(node.right) catch return error.TooDeep;
    }
    return total;
}

// 6b. Bounded recursion: allowed when the algorithm is recursive by nature (a recursive
// descent parser) and every call passes the depth.
fn tree_sum_recursive(nodes: []const TreeNode, index: u32, depth: u32) error{TooDeep}!u64 {
    if (index == node_none) return 0;
    if (depth >= depth_max) return error.TooDeep;
    const node = nodes[index];
    return node.value +
        try tree_sum_recursive(nodes, node.left, depth + 1) +
        try tree_sum_recursive(nodes, node.right, depth + 1);
}

test "bounded tree walk, with and without recursion" {
    const nodes = [_]TreeNode{
        .{ .value = 1, .left = 1, .right = 2 },
        .{ .value = 2, .left = node_none, .right = node_none },
        .{ .value = 3, .left = node_none, .right = node_none },
    };
    try std.testing.expectEqual(6, try tree_sum(&nodes, 0));
    try std.testing.expectEqual(6, try tree_sum_recursive(&nodes, 0, 0));
    var chain: [depth_max + 1]TreeNode = undefined;
    for (&chain, 0..) |*node, i| {
        node.* = .{ .value = 1, .left = @intCast(i + 1), .right = node_none };
    }
    chain[depth_max].left = node_none;
    try std.testing.expectError(error.TooDeep, tree_sum_recursive(&chain, 0, 0));
}

// 7. Static allocation: all memory is taken at init from a limit; the steady state returns
// an error at the limit and never grows.
const Queue = struct {
    items: []u64,
    count: u32 = 0,

    fn init(gpa: Allocator, items_max: u32) !Queue {
        assert(items_max > 0);
        return .{ .items = try gpa.alloc(u64, items_max) };
    }
    fn deinit(queue: *Queue, gpa: Allocator) void {
        gpa.free(queue.items);
    }
    fn push(queue: *Queue, item: u64) error{QueueFull}!void {
        assert(queue.count <= queue.items.len);
        if (queue.count < queue.items.len) {
            queue.items[queue.count] = item;
            queue.count += 1;
        } else {
            return error.QueueFull;
        }
    }
};

test "static queue fails at the limit" {
    const gpa = std.testing.allocator;
    var queue: Queue = try .init(gpa, 2);
    defer queue.deinit(gpa);
    try queue.push(1);
    try queue.push(2);
    try std.testing.expectError(error.QueueFull, queue.push(3));
}

// 8. Large values: initialize in place through an out pointer and pass as `*const`.
const Large = struct {
    table: [4096]u32,
    len: u32,

    fn init(large: *Large) void {
        large.* = .{ .table = @splat(0), .len = 0 }; // written in place: no 16 KiB stack copy
    }
    fn sum(large: *const Large) u64 {
        var total: u64 = 0;
        for (large.table[0..large.len]) |item| total += item;
        return total;
    }
};

test "in-place init" {
    var large: Large = undefined;
    large.init();
    try std.testing.expectEqual(0, large.sum());
}

// 9. Two arguments of the same type become an options struct: the call site names them.
const CopyOptions = struct { source_offset: u64, target_offset: u64, size: u64 };
fn copy_end(options: CopyOptions) u64 {
    return options.target_offset + options.size;
}

test "options struct" {
    const end = copy_end(.{ .source_offset = 0, .target_offset = 10, .size = 20 });
    try std.testing.expectEqual(30, end);
}

// 10. Two tiers of checks. `std.debug.assert` is the default. `hot_assert` is for an assert
// inside a measured hot loop: it is `inline`, so no call can remain in a release build.
// `slow_checks` gates whole-structure verification that is too slow for a usable safe build.
const hot_assert = switch (builtin.mode) {
    .debug => std.debug.assert, // a plain call keeps stack traces exact
    .safe, .fast, .small => (struct {
        inline fn assert(ok: bool) void {
            if (!ok) unreachable;
        }
    }).assert,
};
const slow_checks = std.debug.runtime_safety and builtin.mode == .debug;

fn sorted_insert(items: *std.ArrayList(u32), value: u32) void {
    hot_assert(items.items.len < items.capacity);
    var index: usize = items.items.len;
    items.appendAssumeCapacity(value);
    while (index > 0 and items.items[index - 1] > value) : (index -= 1) {
        items.items[index] = items.items[index - 1];
    }
    items.items[index] = value;
    if (slow_checks) assert(std.sort.isSorted(u32, items.items, {}, std.sort.asc(u32))); // O(n)
}

test "hot assert and slow checks" {
    var buffer: [4]u32 = undefined;
    var items: std.ArrayList(u32) = .initBuffer(&buffer);
    for ([_]u32{ 3, 1, 2 }) |value| sorted_insert(&items, value);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, items.items);
}

// 11. `errdefer comptime unreachable` after the last fallible step: the compiler rejects a
// later `try`, so the commit part below cannot leave a half-updated state.
const Pair = struct {
    a: []u8,
    b: []u8,

    fn resize(pair: *Pair, gpa: Allocator, size: usize) !void {
        const a = try gpa.alloc(u8, size);
        errdefer gpa.free(a);
        const b = try gpa.alloc(u8, size);
        errdefer gpa.free(b);

        errdefer comptime unreachable; // no failure after this line
        gpa.free(pair.a);
        gpa.free(pair.b);
        pair.* = .{ .a = a, .b = b };
    }
};

fn pair_roundtrip(gpa: Allocator) !void {
    var pair: Pair = .{ .a = try gpa.alloc(u8, 1), .b = &.{} };
    defer gpa.free(pair.a);
    defer gpa.free(pair.b);
    try pair.resize(gpa, 8);
}

test "acquire, then commit without failure" {
    // Every allocation fails once: proves each errdefer above.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, pair_roundtrip, .{});
}

// 12. Fail points for errors that are not allocations (I/O, limits). The check is a no-op
// outside tests.
const FailPoint = enum { after_reserve, before_commit };
const fail_points = struct {
    var armed: ?FailPoint = null;

    inline fn check(comptime point: FailPoint) error{Injected}!void {
        if (!builtin.is_test) return;
        if (armed == point) {
            armed = null;
            return error.Injected;
        }
    }
};

fn reserve_and_commit(gpa: Allocator, list: *std.ArrayList(u32)) !void {
    try list.ensureUnusedCapacity(gpa, 2);
    try fail_points.check(.after_reserve);
    const len_before = list.items.len;
    errdefer list.shrinkRetainingCapacity(len_before);
    list.appendAssumeCapacity(1);
    try fail_points.check(.before_commit);
    list.appendAssumeCapacity(2);
}

test "injected failure leaves the state unchanged" {
    const gpa = std.testing.allocator;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    for ([_]FailPoint{ .after_reserve, .before_commit }) |point| {
        fail_points.armed = point;
        try std.testing.expectError(error.Injected, reserve_and_commit(gpa, &list));
        try std.testing.expectEqual(null, fail_points.armed); // it did trip
        try std.testing.expectEqual(0, list.items.len);
    }
    try reserve_and_commit(gpa, &list);
    try std.testing.expectEqual(2, list.items.len);
}

// 13. Return the simplest type that carries the result: void < bool < u64 < ?u64 < !u64.
fn find_first(items: []const u64, needle: u64) ?u32 {
    for (items, 0..) |item, index| {
        if (item == needle) return @intCast(index);
    }
    return null;
}
fn contains(items: []const u64, needle: u64) bool {
    return find_first(items, needle) != null;
}

test "return types" {
    try std.testing.expect(contains(&.{ 1, 2, 3 }, 2));
    try std.testing.expectEqual(null, find_first(&.{ 1, 2, 3 }, 9));
}

// 14. A function that grew too long: the parent keeps the control flow and the state, the
// leaves are pure and take only what they read.
const Stats = struct { count: u32 = 0, sum: u64 = 0, max: u32 = 0 };

fn stats_of_lines(text: []const u8) error{InvalidNumber}!Stats {
    var stats: Stats = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| { // control flow stays here
        if (line.len == 0) continue;
        const value = try parse_value(line); // leaf: no state, no branches of the parent
        stats = stats_add(stats, value);
    }
    return stats;
}
fn parse_value(line: []const u8) error{InvalidNumber}!u32 {
    return std.fmt.parseInt(u32, line, 10) catch return error.InvalidNumber;
}
fn stats_add(stats: Stats, value: u32) Stats {
    return .{ .count = stats.count + 1, .sum = stats.sum + value, .max = @max(stats.max, value) };
}

test "parent owns control flow, leaves are pure" {
    const stats = try stats_of_lines("3\n10\n\n5\n");
    try std.testing.expectEqual(Stats{ .count = 3, .sum = 18, .max = 10 }, stats);
    try std.testing.expectError(error.InvalidNumber, stats_of_lines("x\n"));
}

// 15. Errors are error unions with an explicit set; detail goes in a Diagnostics struct.
const PortError = error{ Empty, NotNumber, TooLarge };
const PortDiagnostics = struct { column: u32 = 0 };

fn port_parse(text: []const u8, diagnostics: ?*PortDiagnostics) PortError!u16 {
    if (text.len == 0) return error.Empty;
    var value: u32 = 0;
    for (text, 0..) |c, i| {
        if (c < '0' or c > '9') {
            if (diagnostics) |d| d.column = @intCast(i + 1);
            return error.NotNumber;
        }
        value = value * 10 + (c - '0');
        if (value > std.math.maxInt(u16)) return error.TooLarge;
    }
    return @intCast(value);
}

/// The edge: the one place where the error becomes text.
fn port_error_text(err: PortError) []const u8 {
    return switch (err) {
        error.Empty => "the port is empty",
        error.NotNumber => "the port is not a number",
        error.TooLarge => "the port is over 65535",
    };
}

/// A lookup miss is a normal answer (`?T`); a broken entry is an error (`E!?T`).
fn port_of(names: []const []const u8, ports: []const []const u8, name: []const u8) PortError!?u16 {
    for (names, ports) |n, p| {
        if (std.mem.eql(u8, n, name)) return try port_parse(p, null);
    }
    return null;
}

test "error union with an explicit set, diagnostics, text at the edge" {
    try std.testing.expectEqual(8080, try port_parse("8080", null));
    var diagnostics: PortDiagnostics = .{};
    try std.testing.expectError(error.NotNumber, port_parse("80x0", &diagnostics));
    try std.testing.expectEqual(3, diagnostics.column);
    try std.testing.expectError(error.TooLarge, port_parse("70000", null));
    try std.testing.expectEqualStrings("the port is empty", port_error_text(error.Empty));
    const names = [_][]const u8{ "web", "bad" };
    const ports = [_][]const u8{ "80", "x" };
    try std.testing.expectEqual(80, try port_of(&names, &ports, "web"));
    try std.testing.expectEqual(null, try port_of(&names, &ports, "none"));
    try std.testing.expectError(error.NotNumber, port_of(&names, &ports, "bad"));
}

// 16. A stored result of work that can fail is a tagged union: no state can say "ready" and also
// carry a failure. The reader must switch over both cases.
const Prepared = union(enum) {
    ready: struct { tree_index: u32 },
    failed: PortError,
};

fn prepare(text: []const u8) Prepared {
    const port = port_parse(text, null) catch |err| return .{ .failed = err };
    return .{ .ready = .{ .tree_index = port } };
}

test "stored result as a tagged union" {
    switch (prepare("80")) {
        .ready => |ready| try std.testing.expectEqual(80, ready.tree_index),
        .failed => return error.TestUnexpectedResult,
    }
    try std.testing.expectEqual(Prepared{ .failed = error.Empty }, prepare(""));
}

// 17. A closed set in decoded input is an enum field: std.json maps the tag name, and an unknown
// word is a parse error at the edge.
const ReviewArgs = struct {
    verdict: enum { approve, changes },
    text: []const u8 = "",
};

test "closed set decoded as an enum" {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(ReviewArgs, gpa, "{\"verdict\":\"changes\"}", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(.changes, parsed.value.verdict);
    try std.testing.expectError(
        error.InvalidEnumTag,
        std.json.parseFromSlice(ReviewArgs, gpa, "{\"verdict\":\"maybe\"}", .{}),
    );
}

test "an enum field also accepts the number of a tag" {
    const gpa = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(ReviewArgs, gpa, "{\"verdict\":1}", .{});
    defer parsed.deinit();
    try std.testing.expectEqual(.changes, parsed.value.verdict);
}

// 18. "No value" is `?T`, so every value of the type stays valid.
const Listener = struct {
    socket: ?u32 = null,
};

test "optional instead of a sentinel" {
    var listener: Listener = .{};
    try std.testing.expect(listener.socket == null);
    listener.socket = 0; // zero is a valid handle, so it cannot mean "none"
    try std.testing.expectEqual(0, listener.socket);
}

// 19. Errors in a function that returns `void` (a callback, a thread entry, a loop handler):
// an expected error has a named arm with the reason, and every other error is logged. A format
// into a buffer sized for the longest text cannot fail; the bound stands next to it.
const Outbox = struct {
    items: [2]u32 = undefined,
    count: u32 = 0,

    fn push(outbox: *Outbox, item: u32) error{ QueueFull, Closed }!void {
        if (item == 0) return error.Closed;
        if (outbox.count == outbox.items.len) return error.QueueFull;
        outbox.items[outbox.count] = item;
        outbox.count += 1;
    }
};

fn on_item(outbox: *Outbox, item: u32) void {
    outbox.push(item) catch |err| switch (err) {
        error.QueueFull => {}, // expected under load: the sender offers the item again
        error.Closed => std.log.warn("{s} failed: {t}", .{ "push", err }),
    };
}

const label_size_max = "item-".len + 10; // maxInt(u32) has 10 digits

fn label(buffer: *[label_size_max]u8, item: u32) []const u8 {
    // The buffer holds the longest text, so the format has no failure left.
    return std.mem.print(buffer, "item-{d}", .{item}) catch unreachable;
}

test "void handler: expected error, logged error, bounded format" {
    var outbox: Outbox = .{};
    for ([_]u32{ 1, 2, 3 }) |item| on_item(&outbox, item);
    try std.testing.expectEqual(2, outbox.count);
    var buffer: [label_size_max]u8 = undefined;
    try std.testing.expectEqualStrings("item-4294967295", label(&buffer, std.math.maxInt(u32)));
}

// 20. Error forms: a merged set in a signature, a parameter for the errors of several callees,
// a check, a verdict that is not a failure, and diagnostics of nested steps.

/// An inline merged set in a signature needs parentheses: in a return type `!` binds tighter
/// than `||`, and a parameter type ends at the first `||` without them.
fn port_copy(gpa: Allocator, text: []const u8) (PortError || Allocator.Error)![]u8 {
    _ = try port_parse(text, null);
    return gpa.dupe(u8, text);
}

/// A parameter that takes the errors of several callees has their merged set as its type: each
/// smaller set coerces to it, and the switch still checks every arm.
fn failure_code(err: (PortError || Allocator.Error || error{MissingKey})) u8 {
    return switch (err) {
        error.Empty, error.NotNumber, error.TooLarge => 2,
        error.MissingKey => 3,
        error.OutOfMemory => 4,
    };
}

/// A function that only checks returns `E!void`; the texts stay in the edge function.
fn port_check(text: []const u8) PortError!void {
    _ = try port_parse(text, null);
}

/// An outcome that is not a failure is an enum; its text is a method.
const Access = enum {
    allowed,
    read_only,
    hidden,

    fn why(access: Access) []const u8 {
        return switch (access) {
            .allowed => "",
            .read_only => "the path is read-only",
            .hidden => "the path is hidden",
        };
    }
};

/// Nested steps: the outer diagnostics hold the inner ones, and the outer text calls the inner
/// text. A text that lives in memory the error path frees is copied out before the return.
const LoadError = PortError || error{MissingKey};
const LoadDiagnostics = struct { line: u32 = 0, port: PortDiagnostics = .{} };
const load_text_size_max = 96;

fn load_ports(
    lines: []const []const u8,
    ports: []u16,
    diagnostics: ?*LoadDiagnostics,
) LoadError!void {
    assert(lines.len == ports.len);
    for (lines, ports, 0..) |line, *port, i| {
        if (diagnostics) |d| d.line = @intCast(i + 1);
        const equals = std.mem.findScalar(u8, line, '=') orelse return error.MissingKey;
        const inner: ?*PortDiagnostics = if (diagnostics) |d| &d.port else null;
        port.* = try port_parse(line[equals + 1 ..], inner);
    }
}

fn load_error_text(
    buffer: *[load_text_size_max]u8,
    err: LoadError,
    diagnostics: LoadDiagnostics,
) []const u8 {
    const what = switch (err) {
        error.MissingKey => "the line has no '='",
        else => |port_err| port_error_text(port_err),
    };
    // The longest text: "line " + 10 digits + ": " + the longest port text (24 bytes).
    return std.mem.print(buffer, "line {d}: {s}", .{ diagnostics.line, what }) catch unreachable;
}

test "error forms" {
    const gpa = std.testing.allocator;
    const copy = try port_copy(gpa, "443");
    defer gpa.free(copy);
    try std.testing.expectError(error.Empty, port_copy(gpa, ""));
    const parse_err: PortError = error.TooLarge;
    try std.testing.expectEqual(2, failure_code(parse_err));
    try std.testing.expectEqual(4, failure_code(error.OutOfMemory));
    try port_check("22");
    try std.testing.expectError(error.NotNumber, port_check("2x"));
    try std.testing.expectEqualStrings("the path is hidden", Access.hidden.why());

    var ports: [2]u16 = undefined;
    var diagnostics: LoadDiagnostics = .{};
    try load_ports(&.{ "web=80", "db=5432" }, &ports, &diagnostics);
    try std.testing.expectEqual(5432, ports[1]);
    const err = load_ports(&.{ "web=80", "db=54x2" }, &ports, &diagnostics);
    try std.testing.expectError(error.NotNumber, err);
    try std.testing.expectEqual(2, diagnostics.line);
    try std.testing.expectEqual(3, diagnostics.port.column);
    var buffer: [load_text_size_max]u8 = undefined;
    try std.testing.expectEqualStrings(
        "line 2: the port is not a number",
        load_error_text(&buffer, error.NotNumber, diagnostics),
    );
    try std.testing.expectError(error.MissingKey, load_ports(&.{"web"}, ports[0..1], &diagnostics));
}
