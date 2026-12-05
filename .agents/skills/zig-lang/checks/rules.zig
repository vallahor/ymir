//! Compiled wrong and right pairs for references/rules.md (Zig 0.17.1).
//! Run: zig test checks/rules.zig
//! A name that starts with `wrong_` or `Wrong` is the form that the rule forbids. It compiles,
//! and that is the point: the compiler does not find it. Where the fault shows at run time, a
//! test states it. The section ids (D2, S5) are the rule ids of SKILL.md.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

// D2. A field that refers to another object is a typed index, not a pointer. The pointer form
// is twice the size on a 64-bit target, and it dangles when the array that holds the nodes grows.
const WrongNode = struct { value: u32, parent: ?*WrongNode };

const NODE_COUNT_MAX = 1 << 20;

const NodeIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    fn from(index: usize) NodeIndex {
        assert(index < NODE_COUNT_MAX);
        return @fromBackingInt(@as(u32, @intCast(index)));
    }
};

const Node = struct { value: u32, parent: NodeIndex };

fn parent_value(nodes: []const Node, index: NodeIndex) ?u32 {
    const parent = nodes[@backingInt(index)].parent;
    if (parent == .none) return null;
    return nodes[@backingInt(parent)].value;
}

test "D2: an index stays valid when the storage grows" {
    const gpa = std.testing.allocator;
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(gpa);
    try nodes.append(gpa, .{ .value = 7, .parent = .none });
    const root: NodeIndex = .from(0);
    for (1..200) |i| try nodes.append(gpa, .{ .value = @intCast(i), .parent = root });
    try std.testing.expectEqual(7, parent_value(nodes.items, .from(199)));
    try std.testing.expectEqual(null, parent_value(nodes.items, root));
    try std.testing.expect(@sizeOf(WrongNode) >= @sizeOf(Node));
}

// D5. Data in variants is a `union(enum)`. The wrong form can hold a state that no variant
// means, and every reader must know which optional field goes with which kind.
const WrongJob = struct {
    kind: enum { queued, running, failed },
    pid: ?u32 = null,
    reason: ?[]const u8 = null,
};

const Job = union(enum) {
    queued,
    running: struct { pid: u32 },
    failed: struct { reason: []const u8 },

    fn pid(job: Job) ?u32 {
        return switch (job) {
            .running => |payload| payload.pid,
            .queued, .failed => null,
        };
    }
};

test "D5: each variant holds only its own fields" {
    const wrong: WrongJob = .{ .kind = .queued, .pid = 41, .reason = "exit 1" };
    try std.testing.expect(wrong.kind == .queued and wrong.pid != null); // a state with no meaning
    const job: Job = .{ .running = .{ .pid = 41 } };
    try std.testing.expectEqual(41, job.pid());
    try std.testing.expectEqual(null, (Job{ .queued = {} }).pid());
}

// D6. Text is decoded once, where it enters. Inside, the value is an enum and a `switch`.
fn wrong_turns_max(agent: []const u8) u32 {
    if (std.mem.eql(u8, agent, "supervisor")) return 400;
    if (std.mem.eql(u8, agent, "oracle")) return 40;
    return 150; // "worker", and also every misspelled or new word
}

const Agent = enum {
    supervisor,
    worker,
    oracle,

    /// The edge: the one place where the word is text.
    fn from_text(text: []const u8) error{UnknownAgent}!Agent {
        return std.meta.stringToEnum(Agent, text) orelse error.UnknownAgent;
    }

    fn turns_max(agent: Agent) u32 {
        return switch (agent) {
            .supervisor => 400,
            .worker => 150,
            .oracle => 40,
        };
    }
};

test "D6: an unknown word is an error at the edge, not a default inside" {
    try std.testing.expectEqual(150, wrong_turns_max("orcale")); // the typo gets the worker limit
    try std.testing.expectError(error.UnknownAgent, Agent.from_text("orcale"));
    const agent = try Agent.from_text("oracle");
    try std.testing.expectEqual(40, agent.turns_max());
}

// S4. A public function names its error set. With an inferred set a caller cannot write a
// `switch` without `else`, and a new failure in a callee changes the API with no diff line.
pub fn wrong_port_parse(text: []const u8) !u16 {
    return port_parse(text);
}

pub const PortError = error{ Empty, NotNumber, TooLarge };

pub fn port_parse(text: []const u8) PortError!u16 {
    if (text.len == 0) return error.Empty;
    var port: u32 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return error.NotNumber;
        port = port * 10 + (byte - '0');
        if (port > std.math.maxInt(u16)) return error.TooLarge;
    }
    return @intCast(port);
}

fn port_error_text(err: PortError) []const u8 {
    return switch (err) { // no `else`: a new member of the set is a compile error here
        error.Empty => "the port is empty",
        error.NotNumber => "the port is not a number",
        error.TooLarge => "the port is above 65535",
    };
}

test "S4: the named set makes the switch of the caller exhaustive" {
    try std.testing.expectEqual(8080, try port_parse("8080"));
    try std.testing.expectError(error.TooLarge, port_parse("65536"));
    try std.testing.expectError(error.NotNumber, port_parse("80a"));
    try std.testing.expectEqualStrings("the port is empty", port_error_text(error.Empty));
    try std.testing.expectEqual(8080, try wrong_port_parse("8080"));
}

// S5. Handle every error. `catch {}` reports success for work that failed.
const Counter = struct {
    count: u32 = 0,

    fn add(counter: *Counter, amount: u32) error{Overflow}!void {
        const sum, const overflow = @addWithOverflow(counter.count, amount);
        if (overflow != 0) return error.Overflow;
        counter.count = sum;
    }
};

fn wrong_add_all(counter: *Counter, amounts: []const u32) void {
    for (amounts) |amount| counter.add(amount) catch {};
}

fn add_all(counter: *Counter, amounts: []const u32) error{Overflow}!void {
    for (amounts) |amount| try counter.add(amount);
}

test "S5: a discarded error hides a wrong total" {
    const amounts = [_]u32{ std.math.maxInt(u32), 1 };
    var wrong: Counter = .{};
    wrong_add_all(&wrong, &amounts); // returns; the caller cannot know that one amount is lost
    try std.testing.expectEqual(std.math.maxInt(u32), wrong.count);
    var counter: Counter = .{};
    try std.testing.expectError(error.Overflow, add_all(&counter, &amounts));
}

// C2. A retry is a counted loop with a named limit and an error at the limit.
const Feed = struct {
    busy_count: u32,

    fn take(feed: *Feed) error{Busy}!u32 {
        if (feed.busy_count > 0) {
            feed.busy_count -= 1;
            return error.Busy;
        }
        return 9;
    }
};

fn wrong_take_retry(feed: *Feed) u32 {
    while (true) return feed.take() catch continue; // never ends while the feed stays busy
}

const RETRY_COUNT_MAX = 3;

fn take_retry(feed: *Feed) error{RetryLimit}!u32 {
    for (0..RETRY_COUNT_MAX) |_| {
        return feed.take() catch |err| switch (err) {
            error.Busy => continue,
        };
    }
    return error.RetryLimit;
}

test "C2: the retry fails at the limit" {
    var ready: Feed = .{ .busy_count = 2 };
    try std.testing.expectEqual(9, try take_retry(&ready));
    var stuck: Feed = .{ .busy_count = RETRY_COUNT_MAX };
    try std.testing.expectError(error.RetryLimit, take_retry(&stuck));
    var short: Feed = .{ .busy_count = 1 };
    try std.testing.expectEqual(9, wrong_take_retry(&short)); // ends only because the input does
}

// C10. Store `u32`. Convert once with `@intCast`, next to the limit that proves the fit.
const WrongSpan = struct { start: usize, len: usize };

const TEXT_SIZE_MAX = 1 << 24;

const Span = struct {
    start: u32,
    len: u32,

    fn from(text: []const u8, needle: u8) error{TextTooLarge}!?Span {
        if (text.len > TEXT_SIZE_MAX) return error.TextTooLarge;
        const start = std.mem.findScalar(u8, text, needle) orelse return null;
        return .{ .start = @intCast(start), .len = @intCast(text.len - start) };
    }

    fn slice(span: Span, text: []const u8) []const u8 {
        return text[span.start..][0..span.len];
    }
};

comptime {
    assert(@sizeOf(Span) == 8);
    assert(@sizeOf(WrongSpan) == 2 * @sizeOf(usize));
}

test "C10: one conversion at the limit" {
    const text = "key=value";
    const span = (try Span.from(text, '=')).?;
    try std.testing.expectEqualStrings("=value", span.slice(text));
    try std.testing.expectEqual(null, try Span.from(text, '#'));
}

// C12. No `anytype` parameter in a new API: the signature names the interface.
fn wrong_write_pair(w: anytype, key: []const u8, value: u32) !void {
    try w.print("{s}={d}\n", .{ key, value });
}

fn write_pair(w: *std.Io.Writer, key: []const u8, value: u32) std.Io.Writer.Error!void {
    try w.print("{s}={d}\n", .{ key, value });
}

test "C12: the signature names what the function needs" {
    var buffer: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try write_pair(&w, "depth", 4);
    try wrong_write_pair(&w, "depth", 4);
    try std.testing.expectEqualStrings("depth=4\ndepth=4\n", w.buffered());
}

// M3. Reserve before the commit, then append with no error path.
const Table = struct {
    names: std.ArrayList([]const u8) = .empty,
    sizes: std.ArrayList(u32) = .empty,

    fn deinit(table: *Table, gpa: Allocator) void {
        table.names.deinit(gpa);
        table.sizes.deinit(gpa);
        table.* = undefined;
    }

    /// A failure of the second append leaves a name without a size.
    fn wrong_add(
        table: *Table,
        gpa: Allocator,
        name: []const u8,
        size: u32,
    ) Allocator.Error!void {
        try table.names.append(gpa, name);
        try table.sizes.append(gpa, size);
    }

    fn add(table: *Table, gpa: Allocator, name: []const u8, size: u32) Allocator.Error!void {
        try table.names.ensureUnusedCapacity(gpa, 1);
        try table.sizes.ensureUnusedCapacity(gpa, 1);
        errdefer comptime unreachable; // no failure after this line
        table.names.appendAssumeCapacity(name);
        table.sizes.appendAssumeCapacity(size);
    }
};

fn table_fill(gpa: Allocator) !void {
    var table: Table = .{};
    defer table.deinit(gpa);
    defer assert(table.names.items.len == table.sizes.items.len);
    for ([_]u32{ 1, 2, 3 }) |size| try table.add(gpa, "name", size);
}

test "M3: every allocation failure leaves the two arrays the same length" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, table_fill, .{});
    var table: Table = .{};
    defer table.deinit(std.testing.allocator);
    try table.wrong_add(std.testing.allocator, "name", 1);
}

// T3. A fixture lookup returns a named error. `unreachable` or `.?` on a missing key is a
// panic: the run reports a crash of the test binary, not one failed test.
const FIXTURES = [_]struct { name: []const u8, port: u16 }{
    .{ .name = "http", .port = 80 },
    .{ .name = "https", .port = 443 },
};

fn wrong_fixture_port(name: []const u8) u16 {
    for (FIXTURES) |fixture| if (std.mem.eql(u8, fixture.name, name)) return fixture.port;
    unreachable;
}

fn fixture_port(name: []const u8) error{FixtureMissing}!u16 {
    for (FIXTURES) |fixture| if (std.mem.eql(u8, fixture.name, name)) return fixture.port;
    return error.FixtureMissing;
}

test "T3: a missing fixture key fails the test without a panic" {
    try std.testing.expectEqual(443, try fixture_port("https"));
    try std.testing.expectError(error.FixtureMissing, fixture_port("smtp"));
    try std.testing.expectEqual(80, wrong_fixture_port("http"));
}

// T13. A test compares the exact value. A prefix check passes on a text that lost its end.
const REFUSAL = "Blocked by the role policy: a worker writes only in its worktree.";
const REFUSAL_CUT = "Blocked by the role policy: a worker writes only in its ";

test "T13: the prefix check passes on the cut text, the exact check does not" {
    try std.testing.expect(std.mem.startsWith(u8, REFUSAL_CUT, "Blocked by the role policy"));
    try std.testing.expect(!std.mem.eql(u8, REFUSAL, REFUSAL_CUT)); // what the exact check sees
    try std.testing.expectEqualStrings(
        "Blocked by the role policy: a worker writes only in its worktree.",
        REFUSAL,
    );
}
