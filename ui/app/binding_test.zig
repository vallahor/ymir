const std = @import("std");
const state_file = @import("state.zig");
const drafts = @import("drafts.zig");
const binding_file = @import("binding.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Binding = binding_file.Binding;
const BindStep = binding_file.BindStep;

fn step_of(
    b: *const Binding,
    session_file: []const u8,
    cwd: []const u8,
    switching: bool,
    exited: bool,
) !BindStep {
    const bound = try b.step(gpa, session_file, cwd, switching, exited);
    gpa.free(bound.key);
    return bound.step;
}

test "state binding: a new session's order" {
    // The old session's file stays in session_file until get_state answers: nothing may
    // attach to it.
    var b: Binding = .{};
    defer b.deinit(gpa);
    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try b.set(gpa, "/s/old.jsonl");
    b.ready = true;
    // The switch starts: the draft goes under the stored key, and the binding is cleared.
    _ = try drafts.put(gpa, &s, b.key, "typed in old", 5, 1);
    b.leave(gpa);
    try testing.expectEqual(
        BindStep.wait,
        try step_of(&b, "/s/old.jsonl", "/p", true, false),
    ); // the switch is pending
    // The switch's answer came (and get_messages), get_state not yet: the old file must not be
    // taken for the new session.
    try testing.expectEqual(BindStep.wait, try step_of(&b, "/s/old.jsonl", "/p", false, false));
    // A get_state asked before the switch, answered while it was pending.
    b.state_answered(true);
    try testing.expectEqual(BindStep.wait, try step_of(&b, "/s/old.jsonl", "/p", false, false));
    // The one asked after the switch's answer.
    b.state_answered(false);
    const bound = try b.step(gpa, "/s/new.jsonl", "/p", false, false);
    defer gpa.free(bound.key);
    try testing.expectEqual(BindStep.arrive, bound.step);
    try testing.expectEqualStrings("/s/new.jsonl", bound.key);
    // The old draft did not leak into the new session.
    try testing.expect(drafts.get(&s, "/s/new.jsonl") == null);
    const old = drafts.get(&s, "/s/old.jsonl").?;
    try testing.expectEqualStrings("typed in old", old.text);
    try b.set(gpa, bound.key);
    try testing.expectEqual(BindStep.keep, try step_of(&b, "/s/new.jsonl", "/p", false, false));
}

test "state binding: a rename, a switch and an exited agent" {
    var b: Binding = .{};
    defer b.deinit(gpa);
    try b.set(gpa, "new:/p");
    b.ready = true;
    try testing.expectEqual(BindStep.rename, try step_of(&b, "/s/a.jsonl", "/p", false, false));
    try b.set(gpa, "/s/a.jsonl");
    try testing.expectEqual(
        BindStep.switch_session,
        try step_of(&b, "/s/b.jsonl", "/p", false, false),
    );
    b.leave(gpa);
    // The agent is gone: the cwd names the composer's session.
    try testing.expectEqual(BindStep.wait, try step_of(&b, "", "/p", false, false));
    try testing.expectEqual(BindStep.arrive, try step_of(&b, "", "/p", false, true));
}
