//! The effort escalation (setting `effort_escalate`, off by default). After a structured failure
//! (a check not ok, a tests, headless or gate run that failed, a failed edit or write), the
//! next request sends one effort level above the base, capped at the model's highest. The
//! base is the `thinking` level's effort (thinking.zig), or the provider's default when the
//! level sends none. After the next pass of such a verification it sends the base again. The
//! effort is not part of the pinned prefix.
//!
//! `on` escalates only where an effort change keeps the provider's prompt cache
//! (`Flags.effort_cache_safe` is `yes`); `force` escalates wherever the model takes effort
//! levels. The batch's outcome comes from the guide's reading of the calls (`Guide.turn`).

const std = @import("std");
const assert = std.debug.assert;
const types = @import("../providers/types.zig");
const descriptor_module = @import("../providers/descriptor.zig");
const thinking = @import("thinking.zig");
const phase_module = @import("guide_phase.zig");

const Effort = types.Effort;
const Descriptor = descriptor_module.Descriptor;

/// The setting's values; text becomes a mode only in the settings layer.
pub const Mode = enum(u8) { off, on, force };

/// What one batch says about the work: the last structured verification or failed edit
/// decides; `none` keeps the state.
pub const Outcome = enum { none, failed, passed };

/// The batch's outcome from its phase ops, in run order. A plain shell command is no
/// structured verification: its exit says nothing the escalation reads.
pub fn outcome_of(ops: []const phase_module.Op) Outcome {
    var outcome: Outcome = .none;
    for (ops) |op| {
        const structured = op.kind == .verify and (op.compile or op.declared);
        if (op.edit_failed) {
            outcome = .failed;
        } else if (structured) {
            outcome = if (op.failed) .failed else .passed;
        }
    }
    return outcome;
}

/// The escalation state of one session. `mode` may change from another thread (a settings
/// change); `up` belongs to the agent's task thread.
pub const State = struct {
    mode: std.atomic.Value(Mode) = .init(.off),
    /// A structured failure waits for its pass: the next request goes one level up.
    up: bool = false,

    pub fn init(mode: Mode) State {
        return .{ .mode = .init(mode) };
    }

    pub fn set_mode(state: *State, mode: Mode) void {
        state.mode.store(mode, .release);
    }

    /// After a batch. With the setting off nothing is kept.
    pub fn after(state: *State, outcome: Outcome) void {
        if (state.mode.load(.acquire) == .off) {
            state.up = false;
            return;
        }
        switch (outcome) {
            .none => {},
            .failed => state.up = true,
            .passed => state.up = false,
        }
    }

    /// The effort of the next request: `base` (null sends none: the provider's default), or
    /// one level above it after a structured failure. The setting turned off clears a pending
    /// escalation.
    pub fn request_effort(
        state: *State,
        descriptor: *const Descriptor,
        model: []const u8,
        base: ?Effort,
    ) ?Effort {
        const mode = state.mode.load(.acquire);
        switch (mode) {
            .off => {
                state.up = false;
                return base;
            },
            .on, .force => {
                if (!state.up) return base;
                return effort_up(descriptor, model, base, mode == .force) orelse base;
            },
        }
    }
};

/// The level above `from` (null: the provider's default) for this model; null when the model
/// takes no effort levels, `from` is already its highest, or the change breaks the provider's
/// prompt cache and `force` is false.
pub fn effort_up(
    descriptor: *const Descriptor,
    model: []const u8,
    from: ?Effort,
    force: bool,
) ?Effort {
    const range = thinking.effort_range(descriptor, model) orelse return null;
    if (!force and descriptor.flags.effort_cache_safe != .yes) return null;
    const start = from orelse range.default;
    if (@backingInt(start) >= @backingInt(range.highest)) return null;
    const next = above(start);
    assert(@backingInt(next) <= @backingInt(range.highest));
    return next;
}

fn above(level: Effort) Effort {
    return switch (level) {
        .low => .medium,
        .medium => .high,
        .high, .xhigh => .xhigh,
    };
}

const testing = std.testing;
const RESPONSES = &descriptor_module.test_chatgpt_direct;
const Guide = @import("guide.zig");

const Call = Guide.Call;

const CHECK_FAIL: Call = .{
    .name = "check",
    .args = "{\"paths\":[\"src\"]}",
    .text = "src/a.zig:3:5: error: x",
    .failed = true,
};
const CHECK_PASS: Call = .{ .name = "check", .args = "{\"paths\":[\"src\"]}", .text = "clean" };
const EDIT: Call = .{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" };
const EDIT_FAIL: Call = .{
    .name = "edit",
    .args = "{\"path\":\"src/a.zig\"}",
    .text = "oldText not found",
    .failed = true,
};
const WRITE_FAIL: Call = .{
    .name = "write",
    .args = "{\"path\":\"src/b.zig\"}",
    .text = "denied",
    .failed = true,
};
const TESTS_FAIL: Call = .{
    .name = "tests",
    .args = "{\"packages\":[\"src\"]}",
    .text = "{\"ok\":false,\"failures\":[{\"name\":\"a.test_x\",\"path\":\"src/a_test.zig\"," ++
        "\"line\":12}]}",
    .failed = true,
};
const TESTS_PASS: Call = .{
    .name = "tests",
    .args = "{\"packages\":[\"src\"]}",
    .text = "{\"ok\":true}",
};
const HEADLESS_FAIL: Call = .{
    .name = "headless",
    .args = "{\"task\":\"t\"}",
    .text = "{\"ok\":false}",
    .failed = true,
};
const GATE_RUNNING: Call = .{ .name = "gate", .args = "{\"state\":\"running\"}" };
const GATE_FAIL: Call = .{
    .name = "gate",
    .args = "{\"exit\":2}",
    .text = "exit 2",
    .failed = true,
};
const GATE_PASS: Call = .{ .name = "gate", .args = "{\"exit\":0}", .text = "exit 0" };
const GREP_MISS: Call = .{
    .name = "bash",
    .args = "{\"command\":\"grep -q x a.txt\"}",
    .failed = true,
};

/// One session's guide and escalation state, and the descriptor and model of its requests.
const Fixture = struct {
    guide: Guide,
    state: State,
    descriptor: Descriptor,
    model: []const u8,

    /// A built-in descriptor by id. An id outside the table is a test failure with an error,
    /// not a crash of the test binary.
    fn init(id: []const u8, model: []const u8, mode: Mode) error{NotBuiltIn}!Fixture {
        const found = descriptor_module.find(id) orelse return error.NotBuiltIn;
        return with_descriptor(found, model, mode);
    }

    fn with_descriptor(descriptor: *const Descriptor, model: []const u8, mode: Mode) Fixture {
        return .{
            .guide = .init(testing.allocator),
            .state = .init(mode),
            .descriptor = descriptor.*,
            .model = model,
        };
    }

    fn deinit(fixture: *Fixture) void {
        fixture.guide.deinit();
    }

    /// One codemode call with these nested calls; the next request's effort.
    fn script(fixture: *Fixture, nested: []const Call) !?Effort {
        return fixture.batch(
            &.{.{ .name = "codemode", .args = "{\"code\":\"x\"}", .nested = nested }},
        );
    }

    fn batch(fixture: *Fixture, calls: []const Call) !?Effort {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        _ = try fixture.guide.turn(arena_state.allocator(), .{ .io = testing.io }, calls, false);
        fixture.state.after(fixture.guide.outcome);
        return fixture.next();
    }

    fn next(fixture: *Fixture) ?Effort {
        return fixture.state.request_effort(&fixture.descriptor, fixture.model, null);
    }
};

test "effort escalation: each structured failure sends one level up, its pass goes back" {
    var f: Fixture = .with_descriptor(RESPONSES, "gpt-6", .on);
    defer f.deinit();
    try testing.expectEqual(null, f.next());
    // check{} not ok: up; an edit is no pass: still up; the check's pass: back.
    try testing.expectEqual(.high, try f.script(&.{ EDIT, CHECK_FAIL }));
    try testing.expectEqual(.high, try f.script(&.{EDIT}));
    try testing.expectEqual(null, try f.script(&.{CHECK_PASS}));
    // A failed edit, then a failed write: up; a passing check: back.
    try testing.expectEqual(.high, try f.script(&.{EDIT_FAIL}));
    try testing.expectEqual(null, try f.script(&.{ EDIT, CHECK_PASS }));
    try testing.expectEqual(.high, try f.script(&.{WRITE_FAIL}));
    try testing.expectEqual(null, try f.script(&.{CHECK_PASS}));
    // tests{} that failed: up; the same run passing: back.
    try testing.expectEqual(.high, try f.script(&.{TESTS_FAIL}));
    try testing.expectEqual(null, try f.script(&.{TESTS_PASS}));
    // headless{} that failed: up.
    try testing.expectEqual(.high, try f.script(&.{HEADLESS_FAIL}));
    try testing.expectEqual(null, try f.script(&.{CHECK_PASS}));
    // gate{}: a running job verifies nothing; its failure goes up, its pass back.
    try testing.expectEqual(null, try f.script(&.{GATE_RUNNING}));
    try testing.expectEqual(.high, try f.script(&.{GATE_FAIL}));
    try testing.expectEqual(.high, try f.script(&.{GATE_RUNNING}));
    try testing.expectEqual(null, try f.script(&.{GATE_PASS}));
    // In one batch the last structured verification or failed edit decides.
    try testing.expectEqual(null, try f.script(&.{ CHECK_FAIL, EDIT, CHECK_PASS }));
    try testing.expectEqual(.high, try f.script(&.{ CHECK_PASS, EDIT_FAIL }));
    try testing.expectEqual(null, try f.script(&.{CHECK_PASS}));
    // A plain shell failure is not a structured one.
    try testing.expectEqual(null, try f.script(&.{GREP_MISS}));
    // A direct (top-level) failed edit too.
    try testing.expectEqual(.high, try f.batch(&.{EDIT_FAIL}));
    // A refused call ran nothing: no pass.
    var refused = CHECK_PASS;
    refused.refused = true;
    try testing.expectEqual(.high, try f.script(&.{refused}));
    try testing.expectEqual(null, try f.script(&.{CHECK_PASS}));
}

test "effort escalation: one level above the default, capped at the model's highest" {
    // An adaptive Anthropic model: the API's default is high, its highest xhigh.
    var opus: Fixture = try .init("anthropic", "claude-opus-5-5", .force);
    defer opus.deinit();
    try testing.expectEqual(.xhigh, try opus.script(&.{CHECK_FAIL}));
    // A second failure: still one level up, not two.
    try testing.expectEqual(.xhigh, try opus.script(&.{CHECK_FAIL}));
    // A 4.6 model stops at high, its default: nothing to send.
    var opus_46: Fixture = try .init("anthropic", "claude-opus-4-6", .force);
    defer opus_46.deinit();
    try testing.expectEqual(null, try opus_46.script(&.{CHECK_FAIL}));
    try testing.expect(opus_46.state.up);
    // A budget model: its default budget is medium's.
    var haiku: Fixture = try .init("anthropic", "claude-haiku-4-5", .force);
    defer haiku.deinit();
    try testing.expectEqual(.high, try haiku.script(&.{CHECK_FAIL}));
    // Responses: medium to high; chat: medium to high, its highest.
    var responses: Fixture = .with_descriptor(RESPONSES, "gpt-6", .force);
    defer responses.deinit();
    try testing.expectEqual(.high, try responses.script(&.{CHECK_FAIL}));
    var chat: Fixture = try .init("openai", "gpt-4.1", .force);
    defer chat.deinit();
    try testing.expectEqual(.high, try chat.script(&.{CHECK_FAIL}));
    // GLM takes no effort levels.
    var glm: Fixture = try .init("zai", "glm-5", .force);
    defer glm.deinit();
    try testing.expectEqual(null, try glm.script(&.{CHECK_FAIL}));
    // A plugin's custom wire: unknown levels.
    var custom: Descriptor = responses.descriptor;
    custom.wire = .custom;
    try testing.expectEqual(null, effort_up(&custom, "m", null, true));
}

test "effort escalation: the ChatGPT route is no built-in: a lookup by id fails" {
    // The subscription routes come from installed plugins, not the built-in table: a test
    // takes RESPONSES directly. A lookup of its id fails with an error instead of a panic.
    try testing.expectEqualStrings("openai-chatgpt", RESPONSES.id);
    try testing.expect(descriptor_module.find(RESPONSES.id) == null);
    try testing.expectError(error.NotBuiltIn, Fixture.init(RESPONSES.id, "gpt-6", .on));
}

test "effort escalation: a thinking level is the base: the request sends it, a failure one above it" {
    var f: Fixture = .with_descriptor(RESPONSES, "gpt-6", .on);
    defer f.deinit();
    try testing.expectEqual(.low, f.state.request_effort(&f.descriptor, f.model, .low));
    _ = try f.script(&.{CHECK_FAIL});
    try testing.expectEqual(.medium, f.state.request_effort(&f.descriptor, f.model, .low));
    // At the model's highest there is no level above: the base stays.
    try testing.expectEqual(.xhigh, f.state.request_effort(&f.descriptor, f.model, .xhigh));
    _ = try f.script(&.{CHECK_PASS});
    try testing.expectEqual(.low, f.state.request_effort(&f.descriptor, f.model, .low));
}

test "effort escalation: off keeps nothing and clears a pending escalation" {
    var f: Fixture = .with_descriptor(RESPONSES, "gpt-6", .off);
    defer f.deinit();
    try testing.expectEqual(null, try f.script(&.{CHECK_FAIL}));
    try testing.expect(!f.state.up);
    // A pending escalation, then the setting off: the next request sends no effort, and the
    // setting on again does not bring the old failure back.
    f.state.set_mode(.force);
    try testing.expectEqual(.high, try f.script(&.{CHECK_FAIL}));
    f.state.set_mode(.off);
    try testing.expectEqual(null, f.next());
    f.state.set_mode(.on);
    try testing.expectEqual(null, f.next());
}

test "effort escalation: on skips a provider whose prompt cache an effort change breaks" {
    // Anthropic: an effort or budget change re-writes the cached messages.
    var haiku: Fixture = try .init("anthropic", "claude-haiku-4-5", .on);
    defer haiku.deinit();
    try testing.expectEqual(null, try haiku.script(&.{CHECK_FAIL}));
    // The failure is known; the provider decides.
    try testing.expect(haiku.state.up);
    haiku.state.set_mode(.force);
    try testing.expectEqual(.high, haiku.next());
    var opus: Fixture = try .init("anthropic", "claude-opus-5-5", .on);
    defer opus.deinit();
    try testing.expectEqual(null, try opus.script(&.{CHECK_FAIL}));
    // Responses: the effort is outside the cached prefix.
    var responses: Fixture = .with_descriptor(RESPONSES, "gpt-6", .on);
    defer responses.deinit();
    try testing.expectEqual(.high, try responses.script(&.{CHECK_FAIL}));
    // A router may map the effort to a thinking budget: not known, so only force.
    var router: Fixture = try .init("openrouter", "x", .on);
    defer router.deinit();
    try testing.expectEqual(null, try router.script(&.{CHECK_FAIL}));
    router.state.set_mode(.force);
    try testing.expectEqual(.high, router.next());
}
