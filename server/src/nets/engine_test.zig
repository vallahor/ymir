//! The engine of a net run on a temporary project.db: firing, split-phase operations, the
//! clock, the limits, lookup-first recovery, digest fencing and a crash at each commit.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const engine = @import("engine.zig");
const blocks = @import("blocks.zig");
const handlers = @import("handlers.zig");
const store = @import("../store/store.zig");

const TestDb = struct {
    tmp: testing.TmpDir,
    db: store.Db,

    fn init() !TestDb {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [256]u8 = undefined;
        const path = try std.mem.printSentinel(
            &buffer,
            ".zig-cache/tmp/{s}/project.db",
            .{&tmp.sub_path},
            0,
        );
        var refusal: store.Refusal = .{};
        return .{ .tmp = tmp, .db = try store.open(.project, path, .read_write, &refusal) };
    }

    fn deinit(t: *TestDb) void {
        t.db.close();
        t.tmp.cleanup();
    }
};

const NET_UP =
    \\# net up
    \\
    \\## Purpose
    \\
    \\Add one to each number.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| a | - | - |
    \\| b | - | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| add | a | b | lua | - |
    \\
    \\## Code
    \\
    \\```lua add.run
    \\return {b = {tok.a + 1}}
    \\```
    \\
;

const NET_FULL =
    \\# net full
    \\
    \\## Purpose
    \\
    \\Move tokens to a place with room for one.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| a | - | - |
    \\| b | 1 | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| move | a | b | lua | - |
    \\
;

const NET_BASH =
    \\# net shell
    \\
    \\## Purpose
    \\
    \\Run one command for each token.
    \\
    \\## Limits
    \\
    \\| limit | value |
    \\|---|---|
    \\| open | 2 |
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| a | - | - |
    \\| b | - | - |
    \\| c | - | - |
    \\| d | - | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| go | a | b | bash | - |
    \\| ask | c | d | worker | - |
    \\
    \\## Code
    \\
    \\```lua go.run
    \\return {cmd = "echo " .. tok.a}
    \\```
    \\
    \\```lua ask.run
    \\return {task = tok.c}
    \\```
    \\
;

const NET_TIMER =
    \\# net later
    \\
    \\## Purpose
    \\
    \\Wait five seconds.
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| a | - | - |
    \\| b | - | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| hold | a | b | timer | - |
    \\
    \\## Code
    \\
    \\```lua hold.run
    \\return {seconds = 5}
    \\```
    \\
;

/// A worker, then a timer, then a lua move; a checkpoint each 4 events.
const NET_CHAIN =
    \\# net chain
    \\
    \\## Purpose
    \\
    \\Work on each job, rest, then finish it.
    \\
    \\## Limits
    \\
    \\| limit | value |
    \\|---|---|
    \\| history | 4 |
    \\
    \\## Places
    \\
    \\| place | capacity | note |
    \\|---|---|---|
    \\| job | - | - |
    \\| worked | - | - |
    \\| rested | - | - |
    \\| done | - | - |
    \\
    \\## Transitions
    \\
    \\| transition | in | out | handler | note |
    \\|---|---|---|---|---|
    \\| work | job | worked | worker | - |
    \\| rest | worked | rested | timer | - |
    \\| finish | rested | done | lua | - |
    \\
    \\## Code
    \\
    \\```lua work.run
    \\return {task = tok.job}
    \\```
    \\
    \\```lua work.done
    \\return {worked = {res.task .. "!"}}
    \\```
    \\
    \\```lua rest.run
    \\return {seconds = 2}
    \\```
    \\
    \\```lua rest.done
    \\return {rested = {tok.worked}}
    \\```
    \\
;

const START_MS: i64 = 1_000_000;

fn started(result: engine.Started) !engine.Run {
    return switch (result) {
        .run => |run| run,
        .refused => |refusals| {
            std.debug.print("{d}: {s}\n", .{ refusals[0].line, refusals[0].text });
            return error.TestUnexpectedResult;
        },
        .failed => |text| {
            std.debug.print("{s}\n", .{text});
            return error.TestUnexpectedResult;
        },
    };
}

fn start_run(
    arena: Allocator,
    db: store.Db,
    id: []const u8,
    text: []const u8,
    tokens: []const engine.StartToken,
) !engine.Run {
    return started(try engine.start(testing.allocator, arena, db, id, text, tokens, "s", START_MS));
}

fn tokens_on(arena: Allocator, run: *const engine.Run, name: []const u8) ![]const []const u8 {
    for (run.net.places, 0..) |place, index| {
        if (std.mem.eql(u8, place.name, name)) {
            return run.place_tokens(arena, @fromBackingInt(@intCast(index)));
        }
    }
    return error.TestUnexpectedResult;
}

fn expect_tokens(
    arena: Allocator,
    run: *const engine.Run,
    name: []const u8,
    want: []const []const u8,
) !void {
    const got = try tokens_on(arena, run, name);
    try testing.expectEqual(want.len, got.len);
    for (want, got) |item, token| try testing.expectEqualStrings(item, token);
}

/// The md line of `needle` in `text`.
fn line_of(text: []const u8, needle: []const u8) !usize {
    const at = std.mem.find(u8, text, needle) orelse return error.TestUnexpectedResult;
    return std.mem.countScalar(u8, text[0..at], '\n') + 1;
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: a block returns the canonical literal of its value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const outcome = try blocks.run(testing.allocator, arena, .{
        .block = "return {b = 1, a = {1, 2}, [3] = 1.0, [\"x y\"] = \"q\\n\"}\n",
        .name = "t.md",
    });
    try testing.expectEqualStrings(
        "{[3] = 1.0, a = {1, 2}, b = 1, [\"x y\"] = \"q\\n\"}",
        outcome.returned.literal,
    );
    const steps = try blocks.run(testing.allocator, arena, .{
        .block = "while true do end\n",
        .name = "t.md",
    });
    try testing.expectEqual(.steps, std.meta.activeTag(steps));
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: a lua firing is one commit and the run ends when nothing can fire" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{
        .{ .place = "a", .token = "1" },
        .{ .place = "a", .token = "2" },
    };
    var run = try start_run(arena, t.db, "R1", NET_UP, &tokens);
    defer run.deinit(gpa);
    try testing.expectEqualStrings(NET_UP, run.text);
    try testing.expectEqualStrings(&engine.digest_of(NET_UP), &run.digest);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqual(0, began.items.len);
    try expect_tokens(arena, &run, "a", &.{});
    try expect_tokens(arena, &run, "b", &.{ "2", "3" });
    try testing.expectEqual(3, run.seq);
    try testing.expectEqual(.ended, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqual(.ended, run.state);
    try testing.expectEqual(4, run.seq);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: an effect firing opens operation RUN.N and settles in a second commit" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{
        .{ .place = "a", .token = "\"x\"" },
        .{ .place = "a", .token = "\"y\"" },
        .{ .place = "a", .token = "\"z\"" },
    };
    var run = try start_run(arena, t.db, "R7", NET_BASH, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    // The limit `open` is 2: the third token waits.
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, began.items);
    try testing.expectEqual(2, run.ops.items.len);
    try testing.expectEqualStrings("R7.1", try run.op_id(arena, run.ops.items[0].number));
    try testing.expectEqualStrings("{cmd = \"echo x\"}", run.ops.items[0].args);
    try expect_tokens(arena, &run, "a", &.{"\"z\""});
    // The bound tokens are in the operations, not on a place, and still count.
    try testing.expectEqual(3, run.token_count());
    began.clearRetainingCapacity();
    try testing.expectEqual(.idle, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqual(.unknown, try engine.settle(&run, gpa, t.db, 9, "true", START_MS));
    const settled = try engine.settle(&run, gpa, t.db, 2, "{exit = 0}", START_MS);
    try testing.expectEqual(.settled, settled);
    try expect_tokens(arena, &run, "b", &.{"{exit = 0}"});
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqualSlices(u32, &.{3}, began.items);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: a timer settles when the injected clock reaches its deadline" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "a", .token = "true" }};
    var run = try start_run(arena, t.db, "R2", NET_TIMER, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    // A timer is no effect of the caller.
    try testing.expectEqual(0, began.items.len);
    try testing.expectEqual(START_MS + 5000, engine.next_deadline(&run).?);
    try testing.expectEqual(0, try engine.tick(&run, gpa, t.db, START_MS + 4999));
    try expect_tokens(arena, &run, "b", &.{});
    try testing.expectEqual(1, try engine.tick(&run, gpa, t.db, START_MS + 5000));
    try expect_tokens(arena, &run, "b", &.{"{at = 1005}"});
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: the rate, the token count and a capacity limit the run" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    var tokens: [12]engine.StartToken = undefined;
    for (&tokens) |*token| token.* = .{ .place = "a", .token = "1" };
    var run = try start_run(arena, t.db, "R3", NET_UP, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    // At most 10 firings in any one second.
    try testing.expectEqual(.rate_limited, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqual(10, (try tokens_on(arena, &run, "b")).len);
    const held = try engine.round(&run, gpa, t.db, START_MS + 999, &began);
    try testing.expectEqual(.rate_limited, held);
    try testing.expectEqual(10, (try tokens_on(arena, &run, "b")).len);
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS + 1000, &began));
    try testing.expectEqual(12, (try tokens_on(arena, &run, "b")).len);

    var many: [257]engine.StartToken = undefined;
    for (&many) |*token| token.* = .{ .place = "a", .token = "1" };
    const too_many = try engine.start(gpa, arena, t.db, "R4", NET_UP, &many, "s", START_MS);
    try testing.expectEqualStrings("the run holds more than 256 tokens", too_many.failed);

    const two = [_]engine.StartToken{
        .{ .place = "a", .token = "1" },
        .{ .place = "a", .token = "2" },
    };
    var full = try start_run(arena, t.db, "R5", NET_FULL, &two);
    defer full.deinit(gpa);
    try testing.expectEqual(.failed, try engine.round(&full, gpa, t.db, START_MS, &began));
    try testing.expectEqual(.failed, full.state);
    // `move` has no run block: the text names its row.
    const line = try line_of(NET_FULL, "| move |");
    try testing.expectEqualStrings(try arena.print(
        "full.md:{d}: move.run: the place \"b\" is full (capacity 1)",
        .{line},
    ), full.failure);
    // The failed firing committed nothing: the second token is still on its place.
    try expect_tokens(arena, &full, "a", &.{"2"});
    try expect_tokens(arena, &full, "b", &.{"1"});
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: a block error names the md line of the block" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "a", .token = "\"text\"" }};
    var run = try start_run(arena, t.db, "R6", NET_UP, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    try testing.expectEqual(.failed, try engine.round(&run, gpa, t.db, START_MS, &began));
    const line = try line_of(NET_UP, "return {b = {tok.a + 1}}");
    const prefix = try arena.print("up.md:{d}: add.run: ", .{line});
    try testing.expectStringStartsWith(run.failure, prefix);
    try expect_tokens(arena, &run, "a", &.{"\"text\""});
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: recovery settles bash as interrupted and gives a worker to its lookup" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{
        .{ .place = "a", .token = "\"x\"" },
        .{ .place = "c", .token = "\"fix\"" },
    };
    {
        var run = try start_run(arena, t.db, "R8", NET_BASH, &tokens);
        defer run.deinit(gpa);
        var began: std.ArrayList(u32) = .empty;
        defer began.deinit(gpa);
        try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
        try testing.expectEqualSlices(u32, &.{ 1, 2 }, began.items);
    }
    // The host stopped here: a new run comes from the log alone.
    var run = try engine.recover(gpa, t.db, "R8");
    defer run.deinit(gpa);
    try testing.expectEqual(2, run.ops.items.len);
    const pending = try engine.recover_effects(&run, gpa, arena, t.db, START_MS + 10);
    try testing.expectEqual(1, pending.len);
    try testing.expectEqual(2, pending[0].number);
    try testing.expectEqual(.worker, pending[0].handler);
    try testing.expectEqual(.lookup, pending[0].recovery);
    try expect_tokens(arena, &run, "b", &.{
        "{branch = \"\", dirty = false, exit = -1, failed = 0, kind = \"none\", ms = 0, " ++
            "outcome = \"interrupted\", passed = 0, run = \"\", skipped = 0, status = \"\", " ++
            "tail = \"\", tip = \"\", worktree = \"\"}",
    });
    try testing.expectEqual(1, run.ops.items.len);
}

// no reference test: git grep -n -i 'petri' a0301b53d -- src (0 hits: no nets in the reference)
// spec: docs/workers.md:676-677 (`stop` settles each open operation as interrupted)
// spec: docs/workers.md:543 (`cancelled` when the run ended without `done{}`)
test "nets engine: stop settles each open operation as interrupted" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{
        .{ .place = "a", .token = "\"x\"" },
        .{ .place = "c", .token = "\"fix\"" },
    };
    var run = try start_run(arena, t.db, "R8s", NET_BASH, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqual(2, run.ops.items.len);
    try testing.expect(try engine.control(&run, gpa, t.db, .stop, "u", START_MS + 1));
    try testing.expectEqual(.stopped, run.state);
    try testing.expectEqual(0, run.ops.items.len);
    try expect_tokens(arena, &run, "b", &.{
        "{branch = \"\", dirty = false, exit = -1, failed = 0, kind = \"none\", ms = 0, " ++
            "outcome = \"interrupted\", passed = 0, run = \"\", skipped = 0, status = \"\", " ++
            "tail = \"\", tip = \"\", worktree = \"\"}",
    });
    try expect_tokens(arena, &run, "d", &.{
        "{branch = \"\", dirty = false, exit = -1, failed = 0, kind = \"none\", ms = 0, " ++
            "outcome = \"interrupted\", passed = 0, run = \"\", skipped = 0, " ++
            "status = \"cancelled\", tail = \"\", tip = \"\", worktree = \"\"}",
    });
    // The fold of the log gives the same stopped run.
    var again = try engine.recover(gpa, t.db, "R8s");
    defer again.deinit(gpa);
    try testing.expectEqual(.stopped, again.state);
    try testing.expectEqual(0, again.ops.items.len);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: an edit needs the current digest and keeps places with tokens" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "a", .token = "1" }};
    var run = try start_run(arena, t.db, "R9", NET_UP, &tokens);
    defer run.deinit(gpa);
    const old = run.digest;
    const stale: [64]u8 = @splat('0');
    const refused = try engine.edit(&run, gpa, arena, t.db, NET_UP, &stale, "user", START_MS);
    try testing.expectEqualStrings(try arena.print(
        "stale edit: the net is at {s} and the edit is based on {s}; read it again",
        .{ &old, &stale },
    ), refused.refused);
    try testing.expectEqualStrings(&old, &run.digest);
    const renamed = try std.mem.replaceOwned(u8, arena, NET_UP, "| a |", "| z |");
    const without_a = try std.mem.replaceOwned(u8, arena, renamed, "| add | a |", "| add | z |");
    const gone = try engine.edit(&run, gpa, arena, t.db, without_a, &old, "user", START_MS);
    try testing.expectEqualStrings("the place \"a\" holds 1 tokens", gone.refused);
    const noted = try std.mem.replaceOwned(u8, arena, NET_UP, "| b | - | - |", "| b | - | out |");
    const done = try engine.edit(&run, gpa, arena, t.db, noted, &old, "user", START_MS);
    try testing.expectEqual(.edited, std.meta.activeTag(done));
    try testing.expectEqualStrings(&engine.digest_of(noted), &run.digest);
    var again = try engine.recover(gpa, t.db, "R9");
    defer again.deinit(gpa);
    try testing.expectEqualStrings(&run.digest, &again.digest);
    try expect_tokens(arena, &again, "a", &.{"1"});
}

/// Runs the net to its end. Each worker effect ends with its arguments as its result, the
/// last started first; a timer waits for the clock. `effects` counts each effect start.
fn drive(gpa: Allocator, db: store.Db, run: *engine.Run, clock: *i64, effects: []u8) !void {
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    var steps: u32 = 0;
    while (steps < 200) : (steps += 1) {
        began.clearRetainingCapacity();
        const progress = try engine.round(run, gpa, db, clock.*, &began);
        for (began.items) |number| effects[number] += 1;
        switch (progress) {
            .ended => return,
            .failed, .not_running => return error.TestUnexpectedResult,
            .rate_limited => {
                clock.* += 1000;
                continue;
            },
            .fired, .idle => {},
        }
        var settled = false;
        var index = run.ops.items.len;
        while (index > 0) {
            index -= 1;
            const op = run.ops.items[index];
            if (run.handler_of(op) == .timer) continue;
            const res = try gpa.dupe(u8, op.args);
            defer gpa.free(res);
            const result = try engine.settle(run, gpa, db, op.number, res, clock.*);
            try testing.expectEqual(.settled, result);
            settled = true;
        }
        if (settled) continue;
        if (engine.next_deadline(run)) |deadline| {
            clock.* = @max(clock.*, deadline);
            _ = try engine.tick(run, gpa, db, clock.*);
        }
    }
    return error.TestUnexpectedResult;
}

/// Runs the example net `name` to its end on fake effect results: each worker passes, each
/// bash command exits 0 on a clean tree, each msg is delivered. `sent` gets the arguments of
/// the last msg operation.
fn run_example(
    gpa: Allocator,
    arena: Allocator,
    db: store.Db,
    name: []const u8,
    tokens: []const engine.StartToken,
    sent: *[]const u8,
) !engine.Run {
    const path = try std.fs.path.join(arena, &.{ "docs/orchestration/examples", name });
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(65536));
    var run = switch (try engine.start(gpa, arena, db, "R", text, tokens, "sup:s1", START_MS)) {
        .run => |value| value,
        .refused, .failed => return error.TestUnexpectedResult,
    };
    errdefer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    var steps: u32 = 0;
    while (steps < 100) : (steps += 1) {
        began.clearRetainingCapacity();
        switch (try engine.round(&run, gpa, db, START_MS, &began)) {
            .ended => return run,
            .failed, .not_running, .rate_limited => return error.TestUnexpectedResult,
            .fired, .idle => {},
        }
        var index = run.ops.items.len;
        while (index > 0) {
            index -= 1;
            const op = run.ops.items[index];
            const res = switch (run.handler_of(op)) {
                .worker => try engine.res_of_record(arena, .{
                    .outcome = .ok,
                    .status = .pass,
                    .run = "yw_fake",
                    .tip = "c0ffee",
                    .worktree = "/w",
                    .dirty = false,
                    .tail = "nothing blocks",
                }),
                .bash => try engine.res_of_record(arena, .{
                    .outcome = .ok,
                    .exit_code = 0,
                    .dirty = false,
                }),
                .msg => msg: {
                    sent.* = try arena.dupe(u8, op.args);
                    break :msg "{id = 1, state = \"delivered\"}";
                },
                else => return error.TestUnexpectedResult,
            };
            const settled = try engine.settle(&run, gpa, db, op.number, res, START_MS);
            try testing.expectEqual(.settled, settled);
        }
    }
    return error.TestUnexpectedResult;
}

// no reference test: git grep -n -i 'petri' a0301b53d -- src (0 hits)
// spec: docs/orchestration/examples/lane-gate-merge.md:7 (it ends in merged or in blocked)
test "nets engine: the lane-gate-merge and review-fan-out-fan-in examples run to their end" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sent: []const u8 = "";
    {
        var t: TestDb = try .init();
        defer t.deinit();
        var run = try run_example(gpa, arena, t.db, "lane-gate-merge.md", &.{.{
            .place = "brief",
            .token = "{task = \"Fix it.\", gate = \"zig build test\"}",
        }}, &sent);
        defer run.deinit(gpa);
        try expect_tokens(arena, &run, "merged", &.{"{exit = 0, head = \"c0ffee\", tail = \"\"}"});
        try expect_tokens(arena, &run, "blocked", &.{});
        try testing.expectEqual(engine.RunState.ended, run.state);
    }
    {
        var t: TestDb = try .init();
        defer t.deinit();
        var run = try run_example(gpa, arena, t.db, "review-fan-out-fan-in.md", &.{.{
            .place = "change",
            .token = "{head = \"c0ffee\"}",
        }}, &sent);
        defer run.deinit(gpa);
        try testing.expectEqualStrings("{text = \"approve c0ffee\\ndocs: pass: nothing blocks\\n" ++
            "tests: pass: nothing blocks\\npolicy: pass: nothing blocks\"}", sent);
        try expect_tokens(arena, &run, "done", &.{"{id = 1, state = \"delivered\"}"});
        try testing.expectEqual(engine.RunState.ended, run.state);
    }
}

fn sorted_done(arena: Allocator, run: *const engine.Run) ![]const []const u8 {
    const tokens = try arena.dupe([]const u8, try tokens_on(arena, run, "done"));
    std.mem.sort([]const u8, tokens, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.before);
    return tokens;
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: a crash at any commit recovers to the same marking" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{
        .{ .place = "job", .token = "\"a\"" },
        .{ .place = "job", .token = "\"b\"" },
        .{ .place = "job", .token = "\"c\"" },
    };
    var effects: [64]u8 = @splat(0);
    var clock = START_MS;
    var reference = try start_run(arena, t.db, "R", NET_CHAIN, &tokens);
    defer reference.deinit(gpa);
    try drive(gpa, t.db, &reference, &clock, &effects);
    const want = try sorted_done(arena, &reference);
    try testing.expectEqual(3, want.len);
    try testing.expectEqualStrings("\"a!\"", want[0]);
    const last = reference.seq;
    // The history limit 4 made checkpoints: recovery folds from one of them.
    try testing.expect(last > 8);

    var crash: u32 = 1;
    while (crash < last) : (crash += 1) {
        // The log as a crash after commit `crash` left it, under another run id.
        var buffer: [256]u8 = undefined;
        const copy_events = try std.mem.printSentinel(&buffer, "INSERT INTO net_event " ++
            "SELECT 'K{d}', seq, at, kind, data FROM net_event WHERE run = 'R' AND seq <= {d}", .{
            crash,
            crash,
        }, 0);
        try t.db.exec(copy_events);
        const copy_run = try std.mem.printSentinel(&buffer, "INSERT INTO net_run " ++
            "SELECT 'K{d}', name, owner, 'running', started, updated FROM net_run " ++
            "WHERE id = 'R'", .{
            crash,
        }, 0);
        try t.db.exec(copy_run);
        const id = try arena.print("K{d}", .{crash});
        var run = try engine.recover(gpa, t.db, id);
        defer run.deinit(gpa);
        try testing.expectEqual(crash, run.seq);
        var again: [64]u8 = @splat(0);
        const pending = try engine.recover_effects(&run, gpa, arena, t.db, START_MS);
        // The lookup finds no effect in this test: the effect starts once, with the same id.
        for (pending) |item| {
            if (item.recovery == .lookup) again[item.number] += 1;
        }
        var after = START_MS;
        if (run.state != .ended) try drive(gpa, t.db, &run, &after, &again);
        for (again) |count| try testing.expect(count <= 1);
        const got = try sorted_done(arena, &run);
        try testing.expectEqual(want.len, got.len);
        for (want, got) |item, token| try testing.expectEqualStrings(item, token);
        try testing.expectEqual(.ended, run.state);
    }
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: a lua self-loop on a capacity-1 place counts its leaving token" {
    const net_loop =
        \\# net loop
        \\
        \\## Purpose
        \\
        \\Increment a counter in place until it reaches 3.
        \\
        \\## Places
        \\
        \\| place | capacity | note |
        \\|---|---|---|
        \\| p | 1 | - |
        \\
        \\## Transitions
        \\
        \\| transition | in | out | handler | note |
        \\|---|---|---|---|---|
        \\| inc | p | p | lua | - |
        \\
        \\## Code
        \\
        \\```lua inc.when
        \\return tok.p < 3
        \\```
        \\
        \\```lua inc.run
        \\return {p = {tok.p + 1}}
        \\```
        \\
    ;
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "p", .token = "1" }};
    var run = try start_run(arena, t.db, "RL", net_loop, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    try expect_tokens(arena, &run, "p", &.{"3"});
    try testing.expectEqual(.ended, try engine.round(&run, gpa, t.db, START_MS, &began));
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: edit keeps places bound in open ops and resumes failed done" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "a", .token = "\"x\"" }};
    var run = try start_run(arena, t.db, "RE", NET_BASH, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    try expect_tokens(arena, &run, "a", &.{});
    try testing.expectEqual(1, run.ops.items.len);
    const old = run.digest;
    // Place `a` has 0 free tokens, but 1 bound token inside open op `go`: removing `a` must fail.
    const drop_a = try std.mem.replaceOwned(u8, arena, NET_BASH, "| a | - | - |\n", "");
    const rewire = try std.mem.replaceOwned(u8, arena, drop_a, "| go | a | b |", "| go | c | b |");
    const refused = try engine.edit(&run, gpa, arena, t.db, rewire, &old, "user", START_MS);
    try testing.expectEqualStrings("the place \"a\" holds 1 tokens", refused.refused);
    // Changing `go`'s input arcs while `go` has an open op must also be refused.
    const add_in = try std.mem.replaceOwned(
        u8,
        arena,
        NET_BASH,
        "| go | a | b |",
        "| go | a, c | b |",
    );
    const open_ref = try engine.edit(&run, gpa, arena, t.db, add_in, &old, "user", START_MS);
    try testing.expectEqualStrings("the transition \"go\" has 1 open operations", open_ref.refused);
    // Changing `go.done` while `go` is open stays allowed; resume settles a failed `done`.
    const bad_done = try std.mem.replaceOwned(
        u8,
        arena,
        NET_BASH,
        "```lua ask.run\n",
        "```lua go.done\nreturn {b = {res.missing + 1}}\n```\n\n```lua ask.run\n",
    );
    const added = try engine.edit(&run, gpa, arena, t.db, bad_done, &old, "user", START_MS);
    try testing.expectEqual(.edited, std.meta.activeTag(added));
    const failed = try engine.settle(&run, gpa, t.db, 1, "{exit = 0}", START_MS);
    try testing.expectEqual(.failed, failed);
    try testing.expectEqual(.failed, run.state);
    try testing.expectEqual(1, run.ops.items.len);
    const fixed_done = try std.mem.replaceOwned(
        u8,
        arena,
        bad_done,
        "return {b = {res.missing + 1}}",
        "return {b = {tok.a .. \":\" .. tostring(res.exit)}}",
    );
    const digest = run.digest;
    const fixed = try engine.edit(&run, gpa, arena, t.db, fixed_done, &digest, "user", START_MS);
    try testing.expectEqual(.edited, std.meta.activeTag(fixed));
    try testing.expect(try engine.control(&run, gpa, t.db, .resume_run, "user", START_MS));
    try testing.expectEqual(.running, run.state);
    try testing.expectEqual(0, run.ops.items.len);
    try expect_tokens(arena, &run, "b", &.{"\"x:0\""});
    var again = try engine.recover(gpa, t.db, "RE");
    defer again.deinit(gpa);
    try testing.expectEqual(0, again.ops.items.len);
    try expect_tokens(arena, &again, "b", &.{"\"x:0\""});
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: a block list built out of key order yields items in 1..n order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const outcome = try blocks.run(testing.allocator, arena, .{
        .block = "local t = {}; t[3] = \"c\"; t[2] = \"b\"; t[1] = \"a\"; return {p = t}\n",
        .name = "t.md",
    });
    try testing.expectEqual(1, outcome.returned.fields.len);
    const items = outcome.returned.fields[0].items orelse return error.TestUnexpectedResult;
    try testing.expectEqual(3, items.len);
    try testing.expectEqualStrings("\"a\"", items[0]);
    try testing.expectEqualStrings("\"b\"", items[1]);
    try testing.expectEqualStrings("\"c\"", items[2]);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: parse_op_args decodes all 7 handlers and refuses unknown arguments" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const b = (try engine.parse_op_args(
        gpa,
        arena,
        .bash,
        "{cmd = \"ls\", timeout = 12}",
    )).args.bash;
    try testing.expectEqualStrings("ls", b.cmd);
    try testing.expectEqual(12, b.timeout_s);
    const c = (try engine.parse_op_args(gpa, arena, .check, "{paths = {\"a.zig\"}}")).args.check;
    try testing.expectEqual(1, c.paths.len);
    try testing.expectEqualStrings("a.zig", c.paths[0]);
    const w = (try engine.parse_op_args(
        gpa,
        arena,
        .worker,
        "{model = \"m\", task = \"go\"}",
    )).args.worker;
    try testing.expectEqualStrings("go", w.task);
    try testing.expectEqualStrings("m", w.model);
    const m = (try engine.parse_op_args(
        gpa,
        arena,
        .msg,
        "{text = \"hi\", to = \"parent\"}",
    )).args.msg;
    try testing.expectEqualStrings("hi", m.text);
    try testing.expectEqualStrings("parent", m.to);
    const a = (try engine.parse_op_args(
        gpa,
        arena,
        .ask_user,
        "{choices = {\"y\", \"n\"}, question = \"ok?\"}",
    )).args.ask_user;
    try testing.expectEqualStrings("ok?", a.question);
    try testing.expectEqual(2, a.choices.len);
    const wt = (try engine.parse_op_args(gpa, arena, .wait, "{runs = {\"yw_1\"}}")).args.wait;
    try testing.expectEqual(1, wt.runs.len);
    try testing.expectEqualStrings("yw_1", wt.runs[0]);
    const tm = (try engine.parse_op_args(gpa, arena, .timer, "{seconds = 3}")).args.timer;
    try testing.expectEqual(3.0, tm.seconds);

    const refused = (try engine.parse_op_args(
        gpa,
        arena,
        .msg,
        "{text = \"hi\", foo = 1}",
    )).refused;
    try testing.expectEqualStrings(
        "unknown argument \"foo\" of msg",
        try refused.text(arena, .msg),
    );
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: an unknown argument in T.run fails the run naming the argument and line" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const net_bad_arg =
        "# net badarg\n\n## Purpose\n\nRefuse unknown handler args.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n| a | - | - |\n| b | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| send | a | b | msg | - |\n\n## Code\n\n" ++
        "```lua send.run\nreturn {text = tok.a, priority = 1}\n```\n";
    const tokens = [_]engine.StartToken{.{ .place = "a", .token = "\"hi\"" }};
    var run = try start_run(arena, t.db, "RBAD", net_bad_arg, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    try testing.expectEqual(.failed, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqual(.failed, run.state);
    const line = try line_of(net_bad_arg, "```lua send.run");
    try testing.expectEqualStrings(
        try arena.print("badarg.md:{d}: send.run: unknown argument \"priority\" of msg", .{line}),
        run.failure,
    );
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: res_of serializes every handler result as canonical Lua that round-trips" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { result: handlers.Result, want: []const u8 }{
        .{
            .result = .{ .msg = .{ .outcome = .ok, .id = 7, .state = .queued } },
            .want = "{id = 7, outcome = \"ok\", state = \"queued\"}",
        },
        .{
            .result = .{ .msg = .{ .outcome = .refused, .tail = "Blocked" } },
            .want = "{id = 0, outcome = \"refused\", state = \"\", tail = \"Blocked\"}",
        },
        .{
            .result = .{ .ask_user = .{ .outcome = .ok, .answer = "line 1\nline 2" } },
            .want = "{answer = \"line 1\\nline 2\", outcome = \"ok\"}",
        },
        .{
            .result = .{ .ask_user = .{ .outcome = .interrupted, .tail = "dismissed" } },
            .want = "{answer = \"\", outcome = \"interrupted\", tail = \"dismissed\"}",
        },
        .{
            .result = .{ .wait = .{
                .outcome = .ok,
                .ended = &.{
                    .{ .run = "yw_1", .status = .pass },
                    .{ .run = "yw_2", .status = .issues },
                },
            } },
            .want = "{ended = {{run = \"yw_1\", status = \"pass\"}, " ++
                "{run = \"yw_2\", status = \"issues\"}}, outcome = \"ok\"}",
        },
        .{
            .result = .{ .wait = .{ .outcome = .timeout, .tail = "timed out" } },
            .want = "{ended = {}, outcome = \"timeout\", tail = \"timed out\"}",
        },
        .{
            .result = .{ .timer = .{ .at = 1700000002 } },
            .want = "{at = 1700000002}",
        },
        .{
            .result = .{ .record = .{ .outcome = .ok, .exit_code = 0, .tail = "ok\n" } },
            .want = "{branch = \"\", dirty = false, exit = 0, failed = 0, kind = \"none\", " ++
                "ms = 0, outcome = \"ok\", passed = 0, run = \"\", skipped = 0, status = \"\", " ++
                "tail = \"ok\\n\", tip = \"\", worktree = \"\"}",
        },
    };
    for (cases) |case| {
        const lit = try engine.res_of(arena, case.result);
        try testing.expectEqualStrings(case.want, lit);
        const block = try std.mem.concat(arena, u8, &.{ "return ", lit, "\n" });
        const evaluated = try blocks.run(gpa, arena, .{ .block = block, .name = "res" });
        try testing.expectEqualStrings(lit, evaluated.returned.literal);
    }
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: msg, ask_user and wait ops settle with typed res values in T.done" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: TestDb = try .init();
    defer t.deinit();
    const net_coord =
        "# net coord\n\n## Purpose\n\nFire msg, ask_user and wait.\n\n## Places\n\n" ++
        "| place | capacity | note |\n|---|---|---|\n" ++
        "| start | - | - |\n| asked | - | - |\n| waited | - | - |\n| done | - | - |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n|---|---|---|---|---|\n" ++
        "| notify | start | asked | msg | - |\n" ++
        "| prompt | asked | waited | ask_user | - |\n" ++
        "| join | waited | done | wait | - |\n\n" ++
        "## Code\n\n" ++
        "```lua notify.run\nreturn {text = tok.start}\n```\n\n" ++
        "```lua notify.done\nreturn {asked = {{id = res.id, state = res.state}}}\n```\n\n" ++
        "```lua prompt.run\nreturn {question = 'Proceed?', choices = {'yes', 'no'}}\n```\n\n" ++
        "```lua prompt.done\nreturn {waited = {{ans = res.answer}}}\n```\n\n" ++
        "```lua join.run\nreturn {runs = {'yw_1'}}\n```\n\n" ++
        "```lua join.done\nreturn {done = {{ans = tok.waited.ans, " ++
        "run = res.ended[1].run, status = res.ended[1].status}}}\n```\n";
    const tokens = [_]engine.StartToken{.{ .place = "start", .token = "\"hello\"" }};
    var run = try start_run(arena, t.db, "RCOORD", net_coord, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);

    // 1. msg op
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqualSlices(u32, &.{1}, began.items);
    const msg_args = (try engine.parse_op_args(gpa, arena, .msg, run.ops.items[0].args)).args.msg;
    try testing.expectEqualStrings("hello", msg_args.text);
    const msg_res = try engine.res_of(arena, .{ .msg = .{
        .outcome = .ok,
        .id = 4,
        .state = .queued,
    } });
    try testing.expectEqual(.settled, try engine.settle(&run, gpa, t.db, 1, msg_res, START_MS + 1));

    // 2. ask_user op
    began.clearRetainingCapacity();
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS + 2, &began));
    try testing.expectEqualSlices(u32, &.{2}, began.items);
    const ask_args = (try engine.parse_op_args(
        gpa,
        arena,
        .ask_user,
        run.ops.items[0].args,
    )).args.ask_user;
    try testing.expectEqualStrings("Proceed?", ask_args.question);
    const ask_res = try engine.res_of(arena, .{ .ask_user = .{
        .outcome = .ok,
        .answer = "yes",
    } });
    try testing.expectEqual(.settled, try engine.settle(&run, gpa, t.db, 2, ask_res, START_MS + 3));

    // 3. wait op
    began.clearRetainingCapacity();
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS + 4, &began));
    try testing.expectEqualSlices(u32, &.{3}, began.items);
    const wait_args = (try engine.parse_op_args(
        gpa,
        arena,
        .wait,
        run.ops.items[0].args,
    )).args.wait;
    try testing.expectEqualStrings("yw_1", wait_args.runs[0]);
    const wait_res = try engine.res_of(arena, .{ .wait = .{
        .outcome = .ok,
        .ended = &.{.{ .run = "yw_1", .status = .pass }},
    } });
    const settled3 = try engine.settle(&run, gpa, t.db, 3, wait_res, START_MS + 5);
    try testing.expectEqual(.settled, settled3);
    try expect_tokens(arena, &run, "done", &.{
        "{ans = \"yes\", run = \"yw_1\", status = \"pass\"}",
    });
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets engine: step fires one transition of a paused run at a time" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try TestDb.init();
    defer t.deinit();

    const step_net =
        "# net stepper\n\n" ++
        "## Purpose\n\nTwo sequential lua transitions for step testing.\n\n" ++
        "## Places\n\n| place | capacity | note |\n|---|---|---|\n" ++
        "| a | - | start |\n| b | - | middle |\n| c | - | end |\n\n" ++
        "## Transitions\n\n| transition | in | out | handler | note |\n" ++
        "|---|---|---|---|---|\n" ++
        "| t1 | a | b | lua | first |\n" ++
        "| t2 | b | c | lua | second |\n\n" ++
        "## Code\n\n```lua t1.run\nreturn {b = {tok.a + 1}}\n```\n\n" ++
        "```lua t2.run\nreturn {c = {tok.b * 10}}\n```\n";
    const tokens = [_]engine.StartToken{.{ .place = "a", .token = "2" }};
    var run = try start_run(arena, t.db, "RSTEP", step_net, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);

    // Running state refuses step.
    try testing.expectEqual(.not_running, try engine.step(&run, gpa, t.db, START_MS, &began));

    // Pause, then step fires only t1 and stays paused.
    try testing.expect(try engine.control(&run, gpa, t.db, .pause, "u", START_MS + 1));
    try testing.expectEqual(.paused, run.state);
    try testing.expectEqual(.fired, try engine.step(&run, gpa, t.db, START_MS + 2, &began));
    try testing.expectEqual(.paused, run.state);
    try testing.expectEqual(@as(u32, 1), run.firings);
    try expect_tokens(arena, &run, "a", &.{});
    try expect_tokens(arena, &run, "b", &.{"3"});
    try expect_tokens(arena, &run, "c", &.{});

    // Second step fires t2 and stays paused.
    try testing.expectEqual(.fired, try engine.step(&run, gpa, t.db, START_MS + 3, &began));
    try testing.expectEqual(.paused, run.state);
    try testing.expectEqual(@as(u32, 2), run.firings);
    try expect_tokens(arena, &run, "b", &.{});
    try expect_tokens(arena, &run, "c", &.{"30"});

    // Third step sees nothing enabled and no open ops: ends the run.
    try testing.expectEqual(.ended, try engine.step(&run, gpa, t.db, START_MS + 4, &began));
    try testing.expectEqual(.ended, run.state);
}
