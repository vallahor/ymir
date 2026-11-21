//! The agent seam of the runner. The runner starts a turn with `prompt`, gives a steer at a
//! message boundary with `steer`, and pulls the turn's output one step at a time with `next`:
//! a message starts, its text grows by deltas, it ends, and at last the turn is done. The runner
//! turns each step into session API events. The native agent replaces `FakeAgent` behind the
//! same interface.

const std = @import("std");
const assert = std.debug.assert;

pub const Output = union(enum) {
    /// An agent message starts.
    message_start,
    /// Text to append to the open message; valid until the next call.
    delta: []const u8,
    /// The open message ends with this whole text; valid until the next call.
    message_end: []const u8,
    /// The turn is done.
    done,
};

pub const Agent = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Starts a turn with the user's text. The agent is idle.
        prompt: *const fn (context: *anyopaque, text: []const u8) error{OutOfMemory}!void,
        /// Adds the user's text to the running turn, after the last message.
        steer: *const fn (context: *anyopaque, text: []const u8) error{OutOfMemory}!void,
        /// Stops the running turn; false: no turn runs.
        abort: *const fn (context: *anyopaque) bool,
        /// The next output of the running turn; null: no turn runs.
        next: *const fn (context: *anyopaque) ?Output,
    };

    pub fn prompt(agent: Agent, text: []const u8) error{OutOfMemory}!void {
        return agent.vtable.prompt(agent.context, text);
    }

    pub fn steer(agent: Agent, text: []const u8) error{OutOfMemory}!void {
        return agent.vtable.steer(agent.context, text);
    }

    pub fn abort(agent: Agent) bool {
        return agent.vtable.abort(agent.context);
    }

    pub fn next(agent: Agent) ?Output {
        return agent.vtable.next(agent.context);
    }
};

/// An agent with no model: each user text gets one reply message, "fake reply: <text>", sent
/// in deltas of at most `DELTA_BYTES`.
pub const FakeAgent = struct {
    gpa: std.mem.Allocator,
    state: State = .idle,
    reply: std.ArrayList(u8) = .empty,
    offset: usize = 0,
    /// Steer texts not answered yet, oldest first.
    steers: std.ArrayList([]u8) = .empty,

    pub const DELTA_BYTES = 16;
    pub const REPLY_PREFIX = "fake reply: ";
    /// The most steers waiting in one turn: the runner's queue limit.
    pub const STEERS_MAX = 64;

    const State = enum { idle, start, deltas, ended, finish };

    pub fn init(gpa: std.mem.Allocator) FakeAgent {
        return .{ .gpa = gpa };
    }

    pub fn deinit(fake: *FakeAgent) void {
        fake.clear_steers();
        fake.steers.deinit(fake.gpa);
        fake.reply.deinit(fake.gpa);
        fake.* = undefined;
    }

    pub fn agent(fake: *FakeAgent) Agent {
        return .{ .context = fake, .vtable = &vtable };
    }

    const vtable: Agent.VTable = .{ .prompt = prompt, .steer = steer, .abort = abort, .next = next };

    fn from(context: *anyopaque) *FakeAgent {
        return @ptrCast(@alignCast(context));
    }

    fn set_reply(fake: *FakeAgent, text: []const u8) error{OutOfMemory}!void {
        fake.reply.clearRetainingCapacity();
        try fake.reply.appendSlice(fake.gpa, REPLY_PREFIX);
        try fake.reply.appendSlice(fake.gpa, text);
        fake.offset = 0;
    }

    fn clear_steers(fake: *FakeAgent) void {
        for (fake.steers.items) |text| fake.gpa.free(text);
        fake.steers.clearRetainingCapacity();
    }

    fn prompt(context: *anyopaque, text: []const u8) error{OutOfMemory}!void {
        const fake = from(context);
        assert(fake.state == .idle);
        try fake.set_reply(text);
        fake.state = .start;
    }

    fn steer(context: *anyopaque, text: []const u8) error{OutOfMemory}!void {
        const fake = from(context);
        assert(fake.state != .idle);
        assert(fake.steers.items.len < STEERS_MAX);
        const copy = try fake.gpa.dupe(u8, text);
        errdefer fake.gpa.free(copy);
        try fake.steers.append(fake.gpa, copy);
    }

    fn abort(context: *anyopaque) bool {
        const fake = from(context);
        if (fake.state == .idle) return false;
        fake.clear_steers();
        fake.state = .idle;
        return true;
    }

    fn next(context: *anyopaque) ?Output {
        const fake = from(context);
        switch (fake.state) {
            .idle => return null,
            .start => {
                fake.state = .deltas;
                return .message_start;
            },
            .deltas => {
                if (fake.offset < fake.reply.items.len) {
                    const end = @min(fake.offset + DELTA_BYTES, fake.reply.items.len);
                    const chunk = fake.reply.items[fake.offset..end];
                    fake.offset = end;
                    return .{ .delta = chunk };
                }
                fake.state = .ended;
                return .{ .message_end = fake.reply.items };
            },
            .ended => {
                if (fake.steers.items.len > 0) {
                    const text = fake.steers.orderedRemove(0);
                    defer fake.gpa.free(text);
                    // Out of memory ends the turn without the steer's reply.
                    fake.set_reply(text) catch {
                        fake.state = .finish;
                        return fake.finish_turn();
                    };
                    fake.state = .deltas;
                    return .message_start;
                }
                return fake.finish_turn();
            },
            .finish => return fake.finish_turn(),
        }
    }

    fn finish_turn(fake: *FakeAgent) Output {
        fake.state = .idle;
        return .done;
    }
};

const testing = std.testing;

test "fake agent: one reply in deltas, then a steer's reply, then done" {
    var fake = FakeAgent.init(testing.allocator);
    defer fake.deinit();
    const agent = fake.agent();
    try testing.expect(agent.next() == null);
    try testing.expect(!agent.abort());
    try agent.prompt("hello there, agent");
    try testing.expect(agent.next().? == .message_start);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    var steps: u32 = 0;
    while (steps < 100) : (steps += 1) {
        const output = agent.next().?;
        switch (output) {
            .delta => |chunk| {
                try testing.expect(chunk.len <= FakeAgent.DELTA_BYTES);
                try text.appendSlice(testing.allocator, chunk);
            },
            .message_end => |whole| {
                try testing.expectEqualStrings(text.items, whole);
                break;
            },
            else => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqualStrings("fake reply: hello there, agent", text.items);
    try agent.steer("more");
    try testing.expect(agent.next().? == .message_start);
    try testing.expectEqualStrings("fake reply: more", agent.next().?.delta);
    try testing.expectEqualStrings("fake reply: more", agent.next().?.message_end);
    try testing.expect(agent.next().? == .done);
    try testing.expect(agent.next() == null);
}
