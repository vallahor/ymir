const std = @import("std");
const workers_file = @import("subagents.zig");

const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Subagents = workers_file.Subagents;

fn name_of(w: *const Subagents, pick: workers_file.Pick) []const u8 {
    return w.profiles.items[pick.index].name;
}

test "state workers: profiles, scopes and fallbacks" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var w: Subagents = .init(gpa);
    defer w.deinit();
    try workers_file.load(&w, io, tmp.dir, workers_file.FILE); // no file: the defaults
    try testing.expectEqual(4, w.profiles.items.len);
    try testing.expectEqualStrings("Balanced", w.profiles.items[0].name);

    // The narrowest scope wins; unknown names fall through.
    var pick = workers_file.pick(&w, "/p", "/p/s.jsonl", "").?;
    try testing.expectEqual(0, pick.index);
    try testing.expectEqual(workers_file.Scope.global, pick.scope);
    try workers_file.set_scope(&w, .project, "/p", "Fast");
    try workers_file.set_scope(&w, .session, "/p/s.jsonl", "Max quality");
    pick = workers_file.pick(&w, "/p", "/p/s.jsonl", "").?;
    try testing.expectEqualStrings("Max quality", name_of(&w, pick));
    try testing.expectEqual(workers_file.Scope.session, pick.scope);
    pick = workers_file.pick(&w, "/p", "/p/other.jsonl", "").?;
    try testing.expectEqualStrings("Fast", name_of(&w, pick));
    // A new session's own pick, not saved yet.
    pick = workers_file.pick(&w, "/p", "", "Save Claude").?;
    try testing.expectEqualStrings("Save Claude", name_of(&w, pick));

    // A copy, a rename (the scopes follow) and a delete (the scopes fall back).
    const copy = try workers_file.profile_copy(&w, 3);
    try testing.expectEqualStrings("Fast 2", w.profiles.items[copy].name);
    try testing.expect(try workers_file.profile_rename(&w, 3, "Quick"));
    try testing.expectEqualStrings("Quick", w.project.get("/p").?);
    try testing.expect(!try workers_file.profile_rename(&w, 3, "Balanced"));
    try testing.expect(workers_file.profile_delete(&w, 3));
    try testing.expect(!w.project.contains("/p"));

    // Near a limit: the workers on that provider take their fallback; main never changes.
    const profile = &w.profiles.items[0];
    profile.routes.set(.main, .{
        .model = "anthropic/claude-opus-5-5",
        .fallback = "openai-codex/gpt-6.1-sol",
    });
    const resolved = workers_file.resolve(profile, &.{"openai-codex"});
    try testing.expectEqualStrings("anthropic/claude-haiku-5-5", resolved.get(.scout).model);
    try testing.expect(resolved.get(.scout).fell);
    try testing.expectEqualStrings("anthropic/claude-sonnet-5-5", resolved.get(.worker).model);
    try testing.expectEqualStrings("anthropic/claude-opus-5-5", resolved.get(.main).model);
    const json = try workers_file.to_json(
        gpa,
        workers_file.resolve(&w.profiles.items[2], &.{}),
        "",
    );
    defer gpa.free(json);
    try testing.expectEqualStrings(
        \\{"worker":{"model":"anthropic/claude-opus-5-5"},"scout":{"model":"openai-codex/gpt-6-luna"},"researcher":{"model":"anthropic/claude-sonnet-5-5"},"reviewer":{"model":"openai-codex/gpt-6-astra"},"planner":{"model":"anthropic/claude-fable-5-1"},"oracle":{"model":"anthropic/claude-fable-5-1"}}
    , json);

    // A round trip.
    w.manual = true;
    try testing.expect(workers_file.save(&w, io, tmp.dir));
    var w2: Subagents = .init(gpa);
    defer w2.deinit();
    try workers_file.load(&w2, io, tmp.dir, workers_file.FILE);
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

// reference: src/state/workers_test.odin:72
test "state workers: the agent's JSON quotes a model as the JSON writer does" {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "quote\"", "{\"worker\":{\"model\":\"quote\\\"\"}}" },
        .{ "back\\slash", "{\"worker\":{\"model\":\"back\\\\slash\"}}" },
        .{ "line\nbreak", "{\"worker\":{\"model\":\"line\\nbreak\"}}" },
        .{ "\x00\x01\x08\t\x0b\x0c\r\x1f", "{\"worker\":{\"model\":" ++
            "\"\\u0000\\u0001\\b\\t\\u000b\\f\\r\\u001f\"}}" },
        .{ "é 日本語 🌍", "{\"worker\":{\"model\":\"é 日本語 🌍\"}}" },
        .{ "invalid\xff\xc0\xaf\xe2\x82", "{\"worker\":{\"model\":\"invalid�����\"}}" },
    };
    for (cases) |case| {
        var resolution: workers_file.Resolution = .initFill(.{});
        resolution.set(.worker, .{ .model = case[0] });
        const actual = try workers_file.to_json(gpa, resolution, "");
        defer gpa.free(actual);
        try testing.expectEqualStrings(case[1], actual);
    }
}

test "state workers: the agent's JSON lives in the caller's allocator" {
    var resolution: workers_file.Resolution = .initFill(.{});
    var model = "model\"\\\n日本語".*;
    resolution.set(.worker, .{ .model = &model });
    var storage: [1024]u8 = undefined;
    var caller = std.heap.FixedBufferAllocator.init(&storage);
    const actual = try workers_file.to_json(caller.allocator(), resolution, "");
    defer caller.allocator().free(actual);
    try testing.expect(@intFromPtr(actual.ptr) >= @intFromPtr(&storage));
    try testing.expect(@intFromPtr(actual.ptr) + actual.len <= @intFromPtr(&storage) + storage.len);
    @memset(&model, 0xa5);
    try testing.expectEqualStrings(
        \\{"worker":{"model":"model\"\\\n日本語"}}
    , actual);
}

test "state workers: the thinking value goes into each worker role" {
    // Also into a role without a model; none: no field.
    var resolution: workers_file.Resolution = .initFill(.{});
    resolution.set(.worker, .{ .model = "a/b" });
    const with = try workers_file.to_json(gpa, resolution, "high");
    defer gpa.free(with);
    try testing.expect(
        std.mem.find(u8, with, "\"worker\":{\"model\":\"a/b\",\"thinking\":\"high\"}") != null,
    );
    try testing.expect(std.mem.find(u8, with, "\"scout\":{\"thinking\":\"high\"}") != null);
    try testing.expect(std.mem.find(u8, with, "\"main\"") == null);
    const without = try workers_file.to_json(gpa, resolution, "");
    defer gpa.free(without);
    try testing.expectEqualStrings("{\"worker\":{\"model\":\"a/b\"}}", without);
}
