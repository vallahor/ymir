const std = @import("std");
const subagents_file = @import("subagents.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Subagents = subagents_file.Subagents;

fn name_of(w: *const Subagents, pick: subagents_file.Pick) []const u8 {
    return w.profiles.items[pick.index].name;
}

test "state subagents: profiles, scopes and fallbacks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var w: Subagents = .init(gpa);
    defer w.deinit();
    try subagents_file.load(&w, io, tmp.dir, subagents_file.FILE); // no file: the defaults
    try testing.expectEqual(4, w.profiles.items.len);
    try testing.expectEqualStrings("Balanced", w.profiles.items[0].name);

    // The narrowest scope wins; unknown names fall through.
    var pick = subagents_file.pick(&w, "/p", "/p/s.jsonl", "").?;
    try testing.expectEqual(0, pick.index);
    try testing.expectEqual(subagents_file.Scope.global, pick.scope);
    try subagents_file.set_scope(&w, .project, "/p", "Fast");
    try subagents_file.set_scope(&w, .session, "/p/s.jsonl", "Max quality");
    pick = subagents_file.pick(&w, "/p", "/p/s.jsonl", "").?;
    try testing.expectEqualStrings("Max quality", name_of(&w, pick));
    try testing.expectEqual(subagents_file.Scope.session, pick.scope);
    pick = subagents_file.pick(&w, "/p", "/p/other.jsonl", "").?;
    try testing.expectEqualStrings("Fast", name_of(&w, pick));
    // A new session's own pick, not saved yet.
    pick = subagents_file.pick(&w, "/p", "", "Save Claude").?;
    try testing.expectEqualStrings("Save Claude", name_of(&w, pick));

    // A copy, a rename (the scopes follow) and a delete (the scopes fall back).
    const copy = try subagents_file.profile_copy(&w, 3);
    try testing.expectEqualStrings("Fast 2", w.profiles.items[copy].name);
    try testing.expect(try subagents_file.profile_rename(&w, 3, "Quick"));
    try testing.expectEqualStrings("Quick", w.project.get("/p").?);
    try testing.expect(!try subagents_file.profile_rename(&w, 3, "Balanced"));
    try testing.expect(subagents_file.profile_delete(&w, 3));
    try testing.expect(!w.project.contains("/p"));

    // Near a limit: the subagents on that provider take their fallback; main never changes.
    const profile = &w.profiles.items[0];
    profile.routes.set(.main, .{
        .model = "anthropic/claude-opus-5-5",
        .fallback = "openai-codex/gpt-6.1-sol",
    });
    const resolved = subagents_file.resolve(profile, &.{"openai-codex"});
    try testing.expectEqualStrings("anthropic/claude-haiku-5-5", resolved.get(.scout).model);
    try testing.expect(resolved.get(.scout).fell);
    try testing.expectEqualStrings("anthropic/claude-sonnet-5-5", resolved.get(.subagent).model);
    try testing.expectEqualStrings("anthropic/claude-opus-5-5", resolved.get(.main).model);
    const json = try subagents_file.to_json(
        gpa,
        subagents_file.resolve(&w.profiles.items[2], &.{}),
        "",
    );
    defer gpa.free(json);
    try testing.expectEqualStrings("{\"subagent\":{\"model\":\"anthropic/claude-opus-5-5\"}," ++
        "\"scout\":{\"model\":\"openai-codex/gpt-6-luna\"}," ++
        "\"researcher\":{\"model\":\"anthropic/claude-sonnet-5-5\"}," ++
        "\"reviewer\":{\"model\":\"openai-codex/gpt-6-astra\"}," ++
        "\"planner\":{\"model\":\"anthropic/claude-fable-5-1\"}," ++
        "\"oracle\":{\"model\":\"anthropic/claude-fable-5-1\"}}", json);

    // A round trip.
    w.manual = true;
    try testing.expect(subagents_file.save(&w, io, tmp.dir));
    var w2: Subagents = .init(gpa);
    defer w2.deinit();
    try subagents_file.load(&w2, io, tmp.dir, subagents_file.FILE);
    try testing.expectEqual(4, w2.profiles.items.len);
    try testing.expectEqualStrings("Max quality", w2.profiles.items[2].name);
    try testing.expectEqualStrings("Fast 2", w2.profiles.items[3].name);
    try testing.expectEqualStrings(
        "openai-codex/gpt-6.1-sol",
        w2.profiles.items[0].routes.get(.main).fallback,
    );
    try testing.expectEqualStrings("Max quality", w2.session.get("/p/s.jsonl").?);
    try testing.expect(w2.manual);
}

// reference: src/state/subagents_test.odin:72
test "state subagents: the agent's JSON quotes a model as the JSON writer does" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "quote\"", "{\"subagent\":{\"model\":\"quote\\\"\"}}" },
        .{ "back\\slash", "{\"subagent\":{\"model\":\"back\\\\slash\"}}" },
        .{ "line\nbreak", "{\"subagent\":{\"model\":\"line\\nbreak\"}}" },
        .{ "\x00\x01\x08\t\x0b\x0c\r\x1f", "{\"subagent\":{\"model\":" ++
            "\"\\u0000\\u0001\\b\\t\\u000b\\f\\r\\u001f\"}}" },
        .{ "é 日本語 🌍", "{\"subagent\":{\"model\":\"é 日本語 🌍\"}}" },
        .{ "invalid\xff\xc0\xaf\xe2\x82", "{\"subagent\":{\"model\":\"invalid�����\"}}" },
    };
    for (cases) |case| {
        var resolution: subagents_file.Resolution = .initFill(.{});
        resolution.set(.subagent, .{ .model = case[0] });
        const actual = try subagents_file.to_json(gpa, resolution, "");
        defer gpa.free(actual);
        try testing.expectEqualStrings(case[1], actual);
    }
}

test "state subagents: the agent's JSON lives in the caller's allocator" {
    var resolution: subagents_file.Resolution = .initFill(.{});
    var model = "model\"\\\n日本語".*;
    resolution.set(.subagent, .{ .model = &model });
    var storage: [1024]u8 = undefined;
    var caller = std.heap.FixedBufferAllocator.init(&storage);
    const actual = try subagents_file.to_json(caller.allocator(), resolution, "");
    defer caller.allocator().free(actual);
    try testing.expect(@intFromPtr(actual.ptr) >= @intFromPtr(&storage));
    try testing.expect(@intFromPtr(actual.ptr) + actual.len <= @intFromPtr(&storage) + storage.len);
    @memset(&model, 0xa5);
    try testing.expectEqualStrings(
        \\{"subagent":{"model":"model\"\\\n日本語"}}
    , actual);
}

test "state subagents: the thinking value goes into each subagent role" {
    // Also into a role without a model; none: no field.
    var resolution: subagents_file.Resolution = .initFill(.{});
    resolution.set(.subagent, .{ .model = "a/b" });
    const with = try subagents_file.to_json(gpa, resolution, "high");
    defer gpa.free(with);
    try testing.expect(
        std.mem.find(u8, with, "\"subagent\":{\"model\":\"a/b\",\"thinking\":\"high\"}") != null,
    );
    try testing.expect(std.mem.find(u8, with, "\"scout\":{\"thinking\":\"high\"}") != null);
    try testing.expect(std.mem.find(u8, with, "\"main\"") == null);
    const without = try subagents_file.to_json(gpa, resolution, "");
    defer gpa.free(without);
    try testing.expectEqualStrings("{\"subagent\":{\"model\":\"a/b\"}}", without);
}
