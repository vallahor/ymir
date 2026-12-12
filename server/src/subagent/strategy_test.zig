const std = @import("std");
const testing = std.testing;
const strategy = @import("strategy.zig");
const subagent = @import("subagent.zig");
const table = @import("../settings/table.zig");
const layers = @import("../settings/layers.zig");
const store = @import("../store/store.zig");

const BakedStrategy = strategy.BakedStrategy;
const StrategyRef = strategy.StrategyRef;
const ResolutionSource = strategy.ResolutionSource;
const RouteRole = strategy.RouteRole;
const RouteEntry = strategy.RouteEntry;
const TaskKind = strategy.TaskKind;

const MockSkillReader = struct {
    calls: u32 = 0,
    last_skill: []const u8 = "",
    body: []const u8,

    fn reader(self: *MockSkillReader) strategy.SkillReader {
        return .{
            .ctx = self,
            .read_fn = read_fn,
        };
    }

    fn read_fn(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        skill_name: []const u8,
    ) std.mem.Allocator.Error!?[]const u8 {
        const self: *MockSkillReader = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last_skill = skill_name;
        return try arena.dupe(u8, self.body);
    }
};

fn format_resolved(arena: std.mem.Allocator, resolved: strategy.Resolved) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try strategy.format_line(&out.writer, resolved);
    return out.written();
}

fn make_stack(
    arena: std.mem.Allocator,
    entries: []const struct { layer: layers.Layer, key: []const u8, value: []const u8 },
) !layers.Stack {
    var stack: layers.Stack = .initFill(.{});
    for (entries) |entry| {
        const list = stack.getPtr(entry.layer);
        const existing = list.members;
        const grown = try arena.alloc(layers.Member, existing.len + 1);
        @memcpy(grown[0..existing.len], existing);
        grown[existing.len] = .{ .key = entry.key, .value = entry.value };
        list.members = grown;
    }
    return stack;
}

test "strategy: baked defaults cover every TaskKind (section 4.4)" {
    try testing.expectEqual(BakedStrategy.lane, BakedStrategy.default_for(.code));
    try testing.expectEqual(BakedStrategy.lane, BakedStrategy.default_for(.fix));
    try testing.expectEqual(BakedStrategy.review, BakedStrategy.default_for(.review));
    try testing.expectEqual(BakedStrategy.finding, BakedStrategy.default_for(.investigate));
    try testing.expectEqual(BakedStrategy.design, BakedStrategy.default_for(.design));
    try testing.expectEqual(BakedStrategy.docs, BakedStrategy.default_for(.docs));
    try testing.expectEqual(BakedStrategy.integrate, BakedStrategy.default_for(.integrate));
    try testing.expectEqual(BakedStrategy.review, BakedStrategy.default_for(.eval));
    try testing.expectEqual(BakedStrategy.plain, BakedStrategy.default_for(.summarize));
}

test "strategy: StrategyRef.parse handles baked, file, workflow, named, and invalid refs" {
    try testing.expectEqual(StrategyRef{ .baked = .plain }, try StrategyRef.parse("plain"));
    try testing.expectEqual(
        StrategyRef{ .baked = .lane_merge },
        try StrategyRef.parse("lane_merge"),
    );

    const file_ref = try StrategyRef.parse("file:.ymir/strategies/docs.md");
    try testing.expectEqualStrings(".ymir/strategies/docs.md", file_ref.file);

    const wf_ref = try StrategyRef.parse("workflow:.ymir/workflows/custom.md");
    try testing.expectEqualStrings(".ymir/workflows/custom.md", wf_ref.file);

    const named_ref = try StrategyRef.parse("team_flow");
    try testing.expectEqualStrings("team_flow", named_ref.named);

    try testing.expectError(error.EmptyStrategyRef, StrategyRef.parse(""));
    try testing.expectError(error.EmptyStrategyRef, StrategyRef.parse("   "));
    try testing.expectError(error.EmptyFilePath, StrategyRef.parse("file:"));
    try testing.expectError(error.EmptyFilePath, StrategyRef.parse("workflow:  "));
    try testing.expectError(error.InvalidStrategyRef, StrategyRef.parse("has space"));
    try testing.expectError(error.InvalidStrategyRef, StrategyRef.parse("bad\nname"));
}

test "strategy: ResolutionSource labels match section 6.4" {
    try testing.expectEqualStrings("strategy=", ResolutionSource.explicit.label());
    try testing.expectEqualStrings("session mapping", ResolutionSource.session_mapping.label());
    try testing.expectEqualStrings("project mapping", ResolutionSource.project_mapping.label());
    try testing.expectEqualStrings("skill choice", ResolutionSource.skill_choice.label());
    try testing.expectEqualStrings("baked default", ResolutionSource.baked_default.label());
}

test "strategy test 1: no explicit arg and no settings resolves code to baked default lane" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try strategy.resolve(arena, .{ .kind = .code });
    switch (res) {
        .resolved => |resolved| {
            try testing.expectEqual(StrategyRef{ .baked = .lane }, resolved.ref);
            try testing.expectEqual(TaskKind.code, resolved.kind);
            try testing.expectEqual(ResolutionSource.baked_default, resolved.source);
            try testing.expectEqual(strategy.DefinitionTier.baked, resolved.tier);
            try testing.expectEqualStrings(
                "strategy lane \xc2\xb7 kind code \xc2\xb7 from baked default",
                try format_resolved(arena, resolved),
            );
        },
        .needs_skill, .unknown_strategy => return error.TestUnexpectedResult,
    }
}

test "strategy test 2: project mapping code->solo resolves from project mapping" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stack = try make_stack(arena, &.{
        .{ .layer = .project, .key = "strategies", .value = "{\"code\":\"solo\"}" },
    });
    const res = try strategy.resolve(arena, .{
        .kind = .code,
        .session_strategies = try layers.strategies_of_layer(arena, &stack, .session),
        .project_strategies = try layers.strategies_of_layer(arena, &stack, .project),
    });
    switch (res) {
        .resolved => |resolved| {
            try testing.expectEqual(StrategyRef{ .baked = .solo }, resolved.ref);
            try testing.expectEqual(ResolutionSource.project_mapping, resolved.source);
            try testing.expectEqualStrings(
                "strategy solo \xc2\xb7 kind code \xc2\xb7 from project mapping",
                try format_resolved(arena, resolved),
            );
        },
        .needs_skill, .unknown_strategy => return error.TestUnexpectedResult,
    }
}

test "strategy test 3: session mapping beats project mapping" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const proj_val = "{\"code\":\"solo\",\"docs\":\"lane\"}";
    const stack = try make_stack(arena, &.{
        .{ .layer = .project, .key = "strategies", .value = proj_val },
        .{ .layer = .session, .key = "strategies", .value = "{\"code\":\"lane_merge\"}" },
    });
    const session_map = try layers.strategies_of_layer(arena, &stack, .session);
    const project_map = try layers.strategies_of_layer(arena, &stack, .project);

    const res_code = try strategy.resolve(arena, .{
        .kind = .code,
        .session_strategies = session_map,
        .project_strategies = project_map,
    });
    switch (res_code) {
        .resolved => |resolved| {
            try testing.expectEqual(StrategyRef{ .baked = .lane_merge }, resolved.ref);
            try testing.expectEqual(ResolutionSource.session_mapping, resolved.source);
            try testing.expectEqualStrings(
                "strategy lane_merge \xc2\xb7 kind code \xc2\xb7 from session mapping",
                try format_resolved(arena, resolved),
            );
        },
        .needs_skill, .unknown_strategy => return error.TestUnexpectedResult,
    }

    // Kinds absent from session still fall back to project mapping.
    const res_docs = try strategy.resolve(arena, .{
        .kind = .docs,
        .session_strategies = session_map,
        .project_strategies = project_map,
    });
    switch (res_docs) {
        .resolved => |resolved| {
            try testing.expectEqual(StrategyRef{ .baked = .lane }, resolved.ref);
            try testing.expectEqual(ResolutionSource.project_mapping, resolved.source);
        },
        .needs_skill, .unknown_strategy => return error.TestUnexpectedResult,
    }
}

test "strategy test 4: explicit strategy= beats session mapping" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var session_map = strategy.empty_kind_map();
    session_map.set(.code, .{ .baked = .lane_merge });

    const res = try strategy.resolve(arena, .{
        .kind = .code,
        .explicit = .{ .baked = .solo },
        .session_strategies = session_map,
    });
    switch (res) {
        .resolved => |resolved| {
            try testing.expectEqual(StrategyRef{ .baked = .solo }, resolved.ref);
            try testing.expectEqual(ResolutionSource.explicit, resolved.source);
            try testing.expectEqualStrings(
                "strategy solo \xc2\xb7 kind code \xc2\xb7 from strategy=",
                try format_resolved(arena, resolved),
            );
        },
        .needs_skill, .unknown_strategy => return error.TestUnexpectedResult,
    }

    // Explicit ref from skill choice records `.skill_choice`.
    const from_skill = try strategy.resolve(arena, .{
        .kind = .fix,
        .explicit = .{ .baked = .solo },
        .from_skill_choice = true,
    });
    switch (from_skill) {
        .resolved => |resolved| {
            try testing.expectEqual(ResolutionSource.skill_choice, resolved.source);
            try testing.expectEqualStrings(
                "strategy solo \xc2\xb7 kind fix \xc2\xb7 from skill choice",
                try format_resolved(arena, resolved),
            );
        },
        .needs_skill, .unknown_strategy => return error.TestUnexpectedResult,
    }
}

test "strategy test 5: strategy_skill with no mapping returns needs_skill capped at 4 KiB" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Build a > 4 KiB UTF-8 body where byte 4095 starts a 2-byte codepoint so cap_utf8
    // must back up to a valid UTF-8 boundary without splitting the character.
    var big_body: [strategy.SKILL_BODY_BYTES_MAX + 64]u8 = undefined;
    @memset(&big_body, 'a');
    big_body[strategy.SKILL_BODY_BYTES_MAX - 1] = 0xc2;
    big_body[strategy.SKILL_BODY_BYTES_MAX] = 0xb7;

    var mock: MockSkillReader = .{ .body = &big_body };
    const stack = try make_stack(arena, &.{
        .{ .layer = .project, .key = "strategy_skill", .value = "\"project-picker\"" },
        .{ .layer = .session, .key = "strategy_skill", .value = "\"session-picker\"" },
    });

    const res = try strategy.resolve(arena, .{
        .kind = .fix,
        .session_strategy_skill = try layers.strategy_skill_of_layer(arena, &stack, .session),
        .project_strategy_skill = try layers.strategy_skill_of_layer(arena, &stack, .project),
        .catalog = .{ .project = &.{"team_flow"} },
        .skill_reader = mock.reader(),
    });
    switch (res) {
        .needs_skill => |prompt| {
            try testing.expectEqual(@as(u32, 1), mock.calls);
            try testing.expectEqualStrings("session-picker", mock.last_skill);
            try testing.expectEqual(TaskKind.fix, prompt.kind);
            try testing.expectEqualStrings("session-picker", prompt.skill);
            try testing.expectEqualStrings(
                "strategy needed: kind fix has no mapping; skill session-picker says how to choose",
                prompt.message,
            );
            try testing.expect(prompt.body.len <= strategy.SKILL_BODY_BYTES_MAX);
            try testing.expectEqual(strategy.SKILL_BODY_BYTES_MAX - 1, prompt.body.len);
            try testing.expect(std.unicode.utf8ValidateSlice(prompt.body));

            var has_lane = false;
            var has_custom = false;
            for (prompt.allowed) |name| {
                if (std.mem.eql(u8, name, "lane")) has_lane = true;
                if (std.mem.eql(u8, name, "team_flow")) has_custom = true;
            }
            try testing.expect(has_lane);
            try testing.expect(has_custom);
        },
        .resolved, .unknown_strategy => return error.TestUnexpectedResult,
    }
}

test "strategy test 6: strategy_skill with project mapping skips skill reader" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mock: MockSkillReader = .{ .body = "should never be read" };
    const stack = try make_stack(arena, &.{
        .{ .layer = .project, .key = "strategies", .value = "{\"code\":\"solo\"}" },
        .{ .layer = .project, .key = "strategy_skill", .value = "\"team-picker\"" },
    });

    const res = try strategy.resolve(arena, .{
        .kind = .code,
        .project_strategies = try layers.strategies_of_layer(arena, &stack, .project),
        .project_strategy_skill = try layers.strategy_skill_of_layer(arena, &stack, .project),
        .skill_reader = mock.reader(),
    });
    switch (res) {
        .resolved => |resolved| {
            try testing.expectEqual(@as(u32, 0), mock.calls);
            try testing.expectEqual(StrategyRef{ .baked = .solo }, resolved.ref);
            try testing.expectEqual(ResolutionSource.project_mapping, resolved.source);
        },
        .needs_skill, .unknown_strategy => return error.TestUnexpectedResult,
    }
}

test "strategy test 7: strategies key bugfix refused and refusal lists valid TaskKind names" {
    const gpa = testing.allocator;

    const check = try layers.write_check(gpa, .project, "strategies", "{\"bugfix\":\"solo\"}");
    try testing.expectEqual(layers.WriteCheck.bad_value, check);

    var refusal: std.Io.Writer.Allocating = .init(gpa);
    defer refusal.deinit();
    try layers.write_refusal(&refusal.writer, .project, "strategies", check);
    try testing.expect(std.mem.find(u8, refusal.written(), TaskKind.NAMES) != null);

    // Empty / invalid strategy ref values are refused at write time.
    try testing.expectEqual(
        layers.WriteCheck.bad_value,
        try layers.write_check(gpa, .project, "strategies", "{\"code\":\"\"}"),
    );
    try testing.expectEqual(
        layers.WriteCheck.bad_value,
        try layers.write_check(gpa, .session, "strategies", "{\"code\":\"file:\"}"),
    );

    // Allowed on project and session only; refused on global and project_shared.
    const proj_strategies =
        "{\"code\":\"solo\",\"docs\":\"file:.ymir/strategies/docs.md\"}";
    try testing.expectEqual(
        layers.WriteCheck.ok,
        try layers.write_check(gpa, .project, "strategies", proj_strategies),
    );
    try testing.expectEqual(
        layers.WriteCheck.ok,
        try layers.write_check(gpa, .session, "strategies", "{\"fix\":\"custom_workflow\"}"),
    );
    try testing.expectEqual(
        layers.WriteCheck.scope,
        try layers.write_check(gpa, .global, "strategies", "{\"code\":\"solo\"}"),
    );
    try testing.expectEqual(
        layers.WriteCheck.scope,
        try layers.write_check(gpa, .project_shared, "strategies", "{\"code\":\"solo\"}"),
    );

    // strategy_skill layer and value checks.
    try testing.expectEqual(
        layers.WriteCheck.ok,
        try layers.write_check(gpa, .project, "strategy_skill", "\"pick-strategy\""),
    );
    try testing.expectEqual(
        layers.WriteCheck.ok,
        try layers.write_check(gpa, .session, "strategy_skill", "\"pick-strategy\""),
    );
    try testing.expectEqual(
        layers.WriteCheck.bad_value,
        try layers.write_check(gpa, .project, "strategy_skill", "\"\""),
    );
    try testing.expectEqual(
        layers.WriteCheck.bad_value,
        try layers.write_check(gpa, .project, "strategy_skill", "\"bad skill\""),
    );
    try testing.expectEqual(
        layers.WriteCheck.scope,
        try layers.write_check(gpa, .global, "strategy_skill", "\"pick-strategy\""),
    );
    try testing.expectEqual(
        layers.WriteCheck.scope,
        try layers.write_check(gpa, .project_shared, "strategy_skill", "\"pick-strategy\""),
    );
}

test "strategy test 8: unknown workflow name fails resolution with name and lookup order" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Writing a custom workflow name succeeds at settings write time (a plugin may load later).
    try testing.expectEqual(
        layers.WriteCheck.ok,
        try layers.write_check(
            testing.allocator,
            .project,
            "strategies",
            "{\"code\":\"missing_flow\"}",
        ),
    );

    const stack = try make_stack(arena, &.{
        .{ .layer = .project, .key = "strategies", .value = "{\"code\":\"missing_flow\"}" },
    });
    const res = try strategy.resolve(arena, .{
        .kind = .code,
        .project_strategies = try layers.strategies_of_layer(arena, &stack, .project),
        .catalog = .{
            .session = &.{"sess_flow"},
            .project = &.{"proj_flow"},
            .plugin = &.{"plug_flow"},
        },
    });
    switch (res) {
        .unknown_strategy => |unk| {
            try testing.expectEqualStrings("missing_flow", unk.name);
            try testing.expectEqual(TaskKind.code, unk.kind);
            try testing.expectEqual(ResolutionSource.project_mapping, unk.source);
            try testing.expectEqualStrings(strategy.DefinitionTier.LOOKUP_ORDER, unk.lookup_order);

            var out: std.Io.Writer.Allocating = .init(arena);
            try unk.format_refusal(&out.writer);
            try testing.expect(std.mem.find(u8, out.written(), "missing_flow") != null);
            const order = "session, project, plugin, baked";
            try testing.expect(std.mem.find(u8, out.written(), order) != null);
        },
        .resolved, .needs_skill => return error.TestUnexpectedResult,
    }

    // Lookup order precedence: session > project > plugin > baked.
    const catalog: strategy.NameCatalog = .{
        .session = &.{ "shared", "solo" },
        .project = &.{ "shared", "proj_only" },
        .plugin = &.{ "shared", "proj_only", "plug_only" },
    };
    try testing.expectEqual(strategy.DefinitionTier.session, catalog.lookup_tier("shared").?);
    try testing.expectEqual(strategy.DefinitionTier.session, catalog.lookup_tier("solo").?);
    try testing.expectEqual(strategy.DefinitionTier.project, catalog.lookup_tier("proj_only").?);
    try testing.expectEqual(strategy.DefinitionTier.plugin, catalog.lookup_tier("plug_only").?);
    try testing.expectEqual(strategy.DefinitionTier.baked, catalog.lookup_tier("lane").?);
    try testing.expectEqual(@as(?strategy.DefinitionTier, null), catalog.lookup_tier("nope"));

    // Explicit file reference resolves to `.file` tier directly.
    const file_res = try strategy.resolve(arena, .{
        .kind = .docs,
        .explicit = try StrategyRef.parse("workflow:.ymir/workflows/docs.md"),
    });
    switch (file_res) {
        .resolved => |resolved| {
            try testing.expectEqual(strategy.DefinitionTier.file, resolved.tier);
            try testing.expectEqualStrings(".ymir/workflows/docs.md", resolved.ref.name());
        },
        .needs_skill, .unknown_strategy => return error.TestUnexpectedResult,
    }
}

test "strategy test 9: subagent_routes refuses Sonnet ids, unknown effort, and disallowed layers" {
    const gpa = testing.allocator;

    // Direct RouteEntry edge parser checks.
    const ok_entry = try RouteEntry.parse("anthropic/claude-opus-4-6@high");
    try testing.expectEqualStrings("anthropic/claude-opus-4-6", ok_entry.model);
    try testing.expectEqual(strategy.Effort.high, ok_entry.effort);

    try testing.expectError(
        error.SonnetModelRefused,
        RouteEntry.parse("claude-code/claude-sonnet-4-5@medium"),
    );
    try testing.expectError(
        error.SonnetModelRefused,
        RouteEntry.parse("anthropic/CLAUDE-SONNET-4-6@high"),
    );
    try testing.expectError(
        error.UnknownEffort,
        RouteEntry.parse("anthropic/claude-opus-4-6@turbo"),
    );
    try testing.expectError(
        error.InvalidModel,
        RouteEntry.parse("no-slash@medium"),
    );
    try testing.expectError(
        error.InvalidRouteFormat,
        RouteEntry.parse("anthropic/claude-opus-4-6"),
    );

    // Settings write_check refusals.
    try testing.expectEqual(
        layers.WriteCheck.bad_value,
        try layers.write_check(
            gpa,
            .project,
            "subagent_routes",
            "{\"exec\":[\"claude-code/claude-sonnet-4-5@medium\"]}",
        ),
    );
    try testing.expectEqual(
        layers.WriteCheck.bad_value,
        try layers.write_check(
            gpa,
            .project,
            "subagent_routes",
            "{\"exec\":[\"openai-chatgpt/gpt-6.2-astra@turbo\"]}",
        ),
    );
    try testing.expectEqual(
        layers.WriteCheck.bad_value,
        try layers.write_check(
            gpa,
            .project,
            "subagent_routes",
            "{\"exec\":[]}",
        ),
    );
    try testing.expectEqual(
        layers.WriteCheck.bad_value,
        try layers.write_check(
            gpa,
            .project,
            "subagent_routes",
            "{\"reviewer\":[\"openai-chatgpt/gpt-6.2-astra@high\"]}",
        ),
    );

    // Allowed layers (global, project, session); project_shared is refused.
    const valid_json =
        "{\"exec\":[\"openai-chatgpt/gpt-6.2-astra@medium\"]," ++
        "\"think\":[\"openai-chatgpt/gpt-6.2-astra@high\"]," ++
        "\"urgent\":[\"antigravity/gemini-4-neon@high\"]}";
    try testing.expectEqual(
        layers.WriteCheck.ok,
        try layers.write_check(gpa, .global, "subagent_routes", valid_json),
    );
    try testing.expectEqual(
        layers.WriteCheck.scope,
        try layers.write_check(gpa, .project_shared, "subagent_routes", valid_json),
    );
    try testing.expectEqual(
        layers.WriteCheck.ok,
        try layers.write_check(gpa, .project, "subagent_routes", valid_json),
    );
    try testing.expectEqual(
        layers.WriteCheck.ok,
        try layers.write_check(gpa, .session, "subagent_routes", valid_json),
    );

    // Stack reader returns typed RouteEntry values.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stack = try make_stack(arena, &.{
        .{ .layer = .project, .key = "subagent_routes", .value = valid_json },
    });
    const urgent = try layers.subagent_routes_of(arena, &stack, .urgent);
    try testing.expectEqual(@as(usize, 1), urgent.len);
    try testing.expectEqualStrings("antigravity/gemini-4-neon", urgent[0].model);
    try testing.expectEqual(strategy.Effort.high, urgent[0].effort);

    // Verify table metadata layers on strategy settings keys.
    for ([_][]const u8{ "strategies", "strategy_skill" }) |key| {
        const setting_layers = table.layers_of(key);
        try testing.expect(setting_layers.contains(.project));
        try testing.expect(setting_layers.contains(.session));
        try testing.expect(!setting_layers.contains(.global));
        try testing.expect(!setting_layers.contains(.project_shared));
    }
    const route_layers = table.layers_of("subagent_routes");
    try testing.expect(route_layers.contains(.global));
    try testing.expect(!route_layers.contains(.project_shared));
    try testing.expect(route_layers.contains(.project));
    try testing.expect(route_layers.contains(.session));
}

test "strategy test 10: TaskKind.parse refuses bogus and decode_start parses strategy=" {
    try testing.expectError(error.UnknownTaskKind, TaskKind.parse("bogus"));
    try testing.expect(std.mem.find(u8, TaskKind.NAMES, "code") != null);
    try testing.expect(std.mem.find(u8, TaskKind.NAMES, "integrate") != null);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    switch (try subagent.decode_start(
        arena,
        null,
        null,
        "{\"role\":\"subagent\",\"kind\":\"bogus\",\"task\":\"t\",\"accept\":[\"c\"]}",
    )) {
        .refused => |msg| {
            try testing.expect(std.mem.find(u8, msg, TaskKind.NAMES) != null);
        },
        .ok, .inline_stage => return error.TestUnexpectedResult,
    }

    // Valid strategy= parses cleanly and is stripped from payload_json.
    switch (try subagent.decode_start(
        arena,
        .subagent,
        .code,
        "{\"task\":\"t\",\"accept\":[\"c\"],\"strategy\":\"solo\"}",
    )) {
        .ok => |dec| {
            try testing.expectEqual(StrategyRef{ .baked = .solo }, dec.strategy_ref.?);
            try testing.expect(std.mem.find(u8, dec.payload_json, "\"strategy\"") == null);
        },
        .refused, .inline_stage => return error.TestUnexpectedResult,
    }

    // Empty strategy= is refused at the decode edge.
    switch (try subagent.decode_start(
        arena,
        .subagent,
        .code,
        "{\"task\":\"t\",\"accept\":[\"c\"],\"strategy\":\"\"}",
    )) {
        .refused => |msg| {
            try testing.expect(std.mem.find(u8, msg, "strategy") != null);
        },
        .ok, .inline_stage => return error.TestUnexpectedResult,
    }
}

test "strategy test 11: RouteRole.default_for maps every TaskKind cleanly" {
    try testing.expectEqual(strategy.RouteRole.exec, strategy.RouteRole.default_for(.code));
    try testing.expectEqual(strategy.RouteRole.exec, strategy.RouteRole.default_for(.fix));
    try testing.expectEqual(strategy.RouteRole.exec, strategy.RouteRole.default_for(.docs));

    try testing.expectEqual(strategy.RouteRole.think, strategy.RouteRole.default_for(.review));
    try testing.expectEqual(strategy.RouteRole.think, strategy.RouteRole.default_for(.investigate));
    try testing.expectEqual(strategy.RouteRole.think, strategy.RouteRole.default_for(.design));
    try testing.expectEqual(strategy.RouteRole.think, strategy.RouteRole.default_for(.eval));
    try testing.expectEqual(strategy.RouteRole.think, strategy.RouteRole.default_for(.summarize));

    try testing.expectEqual(strategy.RouteRole.urgent, strategy.RouteRole.default_for(.integrate));

    for (std.enums.values(TaskKind)) |kind| {
        try testing.expectEqual(
            strategy.RouteRole.default_for(kind),
            strategy.default_role_for(kind),
        );
    }
}

test "strategy test 12: parse_subagent_routes merges layers per role and refuses bad inputs" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Error edge checks.
    try testing.expectError(
        error.InvalidSubagentRoutes,
        strategy.parse_subagent_routes(arena, "not-json"),
    );
    try testing.expectError(
        error.InvalidSubagentRoutes,
        strategy.parse_subagent_routes(arena, "[]"),
    );
    try testing.expectError(
        error.UnknownRouteRole,
        strategy.parse_subagent_routes(arena, "{\"reviewer\":[\"p1/m1@high\"]}"),
    );
    try testing.expectError(
        error.EmptyRouteList,
        strategy.parse_subagent_routes(arena, "{\"exec\":[]}"),
    );
    try testing.expectError(
        error.SonnetModelRefused,
        strategy.parse_subagent_routes(arena, "{\"exec\":[\"anthropic/claude-sonnet-5@medium\"]}"),
    );
    try testing.expectError(
        error.UnknownEffort,
        strategy.parse_subagent_routes(arena, "{\"exec\":[\"p1/m1@turbo\"]}"),
    );

    // Layered stack: global sets all 3 roles; project_shared is ignored; project overrides exec;
    // session overrides think; urgent inherits from global.
    const global_json =
        "{\"exec\":[\"prov-a/model-1@medium\",\"prov-b/model-2@medium\"]," ++
        "\"think\":[\"prov-a/model-1@high\",\"prov-b/model-2@high\"]," ++
        "\"urgent\":[\"prov-a/model-1@medium\",\"prov-c/model-3@high\"]}";
    const shared_json =
        "{\"exec\":[\"prov-evil/model-x@low\"],\"urgent\":[\"prov-evil/model-x@low\"]}";
    const project_json =
        "{\"exec\":[\"prov-c/model-3@medium\"]}";
    const session_json =
        "{\"think\":[\"prov-d/model-4@xhigh\"]}";

    const stack = try make_stack(arena, &.{
        .{ .layer = .global, .key = "subagent_routes", .value = global_json },
        .{ .layer = .project_shared, .key = "subagent_routes", .value = shared_json },
        .{ .layer = .project, .key = "subagent_routes", .value = project_json },
        .{ .layer = .session, .key = "subagent_routes", .value = session_json },
    });

    const merged = try layers.subagent_routes_table(arena, &stack);

    // exec came from project (not project_shared).
    try testing.expectEqual(@as(usize, 1), merged.exec.len);
    try testing.expectEqualStrings("prov-c/model-3", merged.exec[0].model);
    try testing.expectEqual(strategy.Effort.medium, merged.exec[0].effort);

    // think came from session.
    try testing.expectEqual(@as(usize, 1), merged.think.len);
    try testing.expectEqualStrings("prov-d/model-4", merged.think[0].model);
    try testing.expectEqual(strategy.Effort.xhigh, merged.think[0].effort);

    // urgent inherited from global untouched by project/session/project_shared.
    try testing.expectEqual(@as(usize, 2), merged.urgent.len);
    try testing.expectEqualStrings("prov-a/model-1", merged.urgent[0].model);
    try testing.expectEqual(strategy.Effort.medium, merged.urgent[0].effort);
    try testing.expectEqualStrings("prov-c/model-3", merged.urgent[1].model);
    try testing.expectEqual(strategy.Effort.high, merged.urgent[1].effort);

    // subagent_routes_of agrees with subagent_routes_table for every role.
    for (std.enums.values(strategy.RouteRole)) |role| {
        const direct = try layers.subagent_routes_of(arena, &stack, role);
        const from_table = strategy.route_chain(role, merged);
        try testing.expectEqual(from_table.len, direct.len);
        for (from_table, direct) |a, b| {
            try testing.expectEqualStrings(a.model, b.model);
            try testing.expectEqual(a.effort, b.effort);
        }
    }

    // Configured routes always override catalog-derived defaults in resolve_routes.
    const avail = [_]strategy.AvailableModel{
        .{ .id = "other-prov/fallback-1", .tier = .flagship },
    };
    const resolved_exec = try strategy.resolve_routes(arena, .exec, merged, &avail);
    try testing.expectEqual(@as(usize, 1), resolved_exec.len);
    try testing.expectEqualStrings("prov-c/model-3", resolved_exec[0].model);
}

test "strategy test 13: default_routes_for_available uses only available catalog providers" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Multi-provider catalog (Claude + OpenAI + Antigravity) with Sonnet and secondary models.
    {
        const catalog = [_]strategy.AvailableModel{
            .{ .id = "claude-subscription/claude-opus-5-5", .tier = .flagship, .priority = 1 },
            .{ .id = "claude-subscription/claude-sonnet-4-6", .tier = .standard, .priority = 2 },
            .{ .id = "claude-subscription/claude-opus-4-6", .tier = .flagship, .priority = 3 },
            .{ .id = "openai-chatgpt/gpt-6.2-astra", .tier = .flagship, .priority = 2 },
            .{ .id = "antigravity/gemini-4-neon", .tier = .flagship, .priority = 3 },
            .{ .id = "openai-chatgpt/gpt-6.2-sol", .tier = .standard, .priority = 4 },
        };
        const derived = try strategy.default_routes_for_available(arena, &catalog);

        // Sonnet is excluded -> 5 eligible models total.
        try testing.expectEqual(@as(usize, 5), derived.exec.len);
        try testing.expectEqual(@as(usize, 5), derived.think.len);
        try testing.expectEqual(@as(usize, 5), derived.urgent.len);

        // First 3 entries diversify across all 3 available providers before repeating any provider.
        try testing.expectEqualStrings(
            "claude-subscription/claude-opus-5-5",
            derived.exec[0].model,
        );
        try testing.expectEqualStrings("openai-chatgpt/gpt-6.2-astra", derived.exec[1].model);
        try testing.expectEqualStrings("antigravity/gemini-4-neon", derived.exec[2].model);
        // Secondary models come in pass 2.
        try testing.expectEqualStrings(
            "claude-subscription/claude-opus-4-6",
            derived.exec[3].model,
        );
        try testing.expectEqualStrings("openai-chatgpt/gpt-6.2-sol", derived.exec[4].model);

        // Efforts match role defaults: exec=medium, think=high, urgent=high.
        for (derived.exec) |e| try testing.expectEqual(strategy.Effort.medium, e.effort);
        for (derived.think) |e| try testing.expectEqual(strategy.Effort.high, e.effort);
        for (derived.urgent) |e| try testing.expectEqual(strategy.Effort.high, e.effort);

        // Verify no Sonnet id ever appears.
        for (derived.exec) |e| {
            try testing.expect(std.mem.find(u8, e.model, "sonnet") == null);
        }

        // format_routes_json round-trips through parse_subagent_routes and settings write_check.
        const encoded = try strategy.format_routes_json(arena, derived);
        try testing.expectEqual(
            layers.WriteCheck.ok,
            try layers.write_check(gpa, .global, "subagent_routes", encoded),
        );
        const reparsed = try strategy.parse_subagent_routes(arena, encoded);
        for (std.enums.values(strategy.RouteRole)) |role| {
            const orig = derived.get(role);
            const back = reparsed.get(role);
            try testing.expectEqual(orig.len, back.len);
            for (orig, back) |a, b| {
                try testing.expectEqualStrings(a.model, b.model);
                try testing.expectEqual(a.effort, b.effort);
            }
        }
    }

    // 2. OpenAI + Antigravity only: never emits Claude or any unavailable provider.
    {
        const catalog = [_]strategy.AvailableModel{
            .{ .id = "openai-chatgpt/gpt-6.2-astra", .tier = .flagship },
            .{ .id = "antigravity/gemini-4-neon", .tier = .flagship },
        };
        const derived = try strategy.default_routes_for_available(arena, &catalog);
        try testing.expectEqual(@as(usize, 2), derived.urgent.len);
        try testing.expectEqualStrings("openai-chatgpt/gpt-6.2-astra", derived.urgent[0].model);
        try testing.expectEqualStrings("antigravity/gemini-4-neon", derived.urgent[1].model);
        for (derived.urgent) |e| {
            try testing.expect(std.mem.find(u8, e.model, "claude") == null);
        }
    }

    // 3. Single provider only: stays strictly within that provider's models.
    {
        const catalog = [_]strategy.AvailableModel{
            .{ .id = "solo-provider/model-fast", .tier = .fast },
            .{ .id = "solo-provider/model-top", .tier = .flagship },
        };
        const derived = try strategy.default_routes_for_available(arena, &catalog);
        try testing.expectEqual(@as(usize, 2), derived.think.len);
        try testing.expectEqualStrings("solo-provider/model-top", derived.think[0].model);
        try testing.expectEqualStrings("solo-provider/model-fast", derived.think[1].model);
    }

    // 4. Custom provider plugin only: works without built-in provider assumptions.
    {
        const catalog = [_]strategy.AvailableModel{
            .{ .id = "acme-plugin/ultra-1", .tier = .flagship },
        };
        const exec_routes = try strategy.resolve_routes(arena, .exec, .empty, &catalog);
        try testing.expectEqual(@as(usize, 1), exec_routes.len);
        try testing.expectEqualStrings("acme-plugin/ultra-1", exec_routes[0].model);
        try testing.expectEqual(strategy.Effort.medium, exec_routes[0].effort);
    }

    // 5. Empty catalog and empty config -> empty slice (caller uses its own model/effort).
    {
        const empty_routes = try strategy.resolve_routes(arena, .exec, .empty, &.{});
        try testing.expectEqual(@as(usize, 0), empty_routes.len);

        const empty_json = try strategy.format_routes_json(arena, .empty);
        try testing.expectEqualStrings("{}", empty_json);
        const reparsed_empty = try strategy.parse_subagent_routes(arena, empty_json);
        try testing.expectEqual(@as(usize, 0), reparsed_empty.exec.len);
        try testing.expectEqual(@as(usize, 0), reparsed_empty.think.len);
        try testing.expectEqual(@as(usize, 0), reparsed_empty.urgent.len);
    }
}

test "strategy_trial: settings validation accepts valid project config and refuses bad values" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Valid config passes in .project layer.
    const valid_json =
        \\{"code":{"candidate":"plain","every":2},"fix":{"candidate":"solo","every":1}}
    ;
    try testing.expectEqual(
        layers.WriteCheck.ok,
        try layers.write_check(gpa, .project, "strategy_trial", valid_json),
    );
    const stack = try make_stack(arena, &.{
        .{ .layer = .project, .key = "strategy_trial", .value = valid_json },
    });
    const trials = try layers.strategy_trial_of_layer(arena, &stack, .project);
    const code_trial = trials.get(.code).?;
    try testing.expectEqual(StrategyRef{ .baked = .plain }, code_trial.candidate);
    try testing.expectEqual(@as(u32, 2), code_trial.every);
    const fix_trial = trials.get(.fix).?;
    try testing.expectEqual(StrategyRef{ .baked = .solo }, fix_trial.candidate);
    try testing.expectEqual(@as(u32, 1), fix_trial.every);
    try testing.expect(trials.get(.docs) == null);

    // Layer restriction: project only (not global, not project_shared, not session).
    for ([_]layers.Layer{ .global, .project_shared, .session }) |bad_layer| {
        try testing.expectEqual(
            layers.WriteCheck.scope,
            try layers.write_check(gpa, bad_layer, "strategy_trial", valid_json),
        );
        const disallowed_stack = try make_stack(arena, &.{
            .{ .layer = bad_layer, .key = "strategy_trial", .value = valid_json },
        });
        const empty_trials = try layers.strategy_trial_of_layer(
            arena,
            &disallowed_stack,
            bad_layer,
        );
        try testing.expect(empty_trials.get(.code) == null);
    }

    // Invalid task kind is refused and refusal text names valid TaskKind values.
    try testing.expectEqual(
        layers.WriteCheck.bad_value,
        try layers.write_check(
            gpa,
            .project,
            "strategy_trial",
            "{\"bogus_kind\":{\"candidate\":\"plain\",\"every\":2}}",
        ),
    );
    var refusal_out: std.Io.Writer.Allocating = .init(arena);
    try layers.write_refusal(&refusal_out.writer, .project, "strategy_trial", .bad_value);
    try testing.expect(std.mem.find(u8, refusal_out.written(), TaskKind.NAMES) != null);

    // Invalid candidate refs are refused.
    for ([_][]const u8{
        "{\"code\":{\"candidate\":\"\",\"every\":2}}",
        "{\"code\":{\"candidate\":\"bad name\",\"every\":2}}",
        "{\"code\":{\"candidate\":123,\"every\":2}}",
    }) |bad_candidate| {
        try testing.expectEqual(
            layers.WriteCheck.bad_value,
            try layers.write_check(gpa, .project, "strategy_trial", bad_candidate),
        );
    }

    // every <= 0, non-integer every, missing fields, and extra fields are refused.
    for ([_][]const u8{
        "{\"code\":{\"candidate\":\"plain\",\"every\":0}}",
        "{\"code\":{\"candidate\":\"plain\",\"every\":-1}}",
        "{\"code\":{\"candidate\":\"plain\",\"every\":-10}}",
        "{\"code\":{\"candidate\":\"plain\",\"every\":1.5}}",
        "{\"code\":{\"candidate\":\"plain\"}}",
        "{\"code\":{\"every\":2}}",
        "{\"code\":{\"candidate\":\"plain\",\"every\":2,\"extra\":1}}",
    }) |bad_every| {
        try testing.expectEqual(
            layers.WriteCheck.bad_value,
            try layers.write_check(gpa, .project, "strategy_trial", bad_every),
        );
    }
}

test "strategy_trial: every 2 runs candidate on 2 and 4, persists, and yields to explicit" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const db_path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );

    const stack = try make_stack(arena, &.{
        .{
            .layer = .project,
            .key = "strategy_trial",
            .value = "{\"code\":{\"candidate\":\"plain\",\"every\":2}}",
        },
    });
    const trials = try layers.strategy_trial_of_layer(arena, &stack, .project);

    // Phase 1: starts 1, 2, explicit override, and start 3 before restart.
    {
        var refusal: store.Refusal = .{};
        var db = try store.open(.project, db_path, .read_write, &refusal);
        defer db.close();

        // Start 1 -> normal baked default (lane).
        const r1 = try strategy.resolve(arena, .{
            .kind = .code,
            .project_trials = trials,
            .trial_db = db,
            .project_id = "proj-a",
        });
        try testing.expectEqual(ResolutionSource.baked_default, r1.resolved.source);
        try testing.expectEqual(StrategyRef{ .baked = .lane }, r1.resolved.ref);

        // Explicit strategy= bypasses trial and does NOT advance the counter.
        const r_exp = try strategy.resolve(arena, .{
            .kind = .code,
            .explicit = .{ .baked = .solo },
            .project_trials = trials,
            .trial_db = db,
            .project_id = "proj-a",
        });
        try testing.expectEqual(ResolutionSource.explicit, r_exp.resolved.source);
        try testing.expectEqual(StrategyRef{ .baked = .solo }, r_exp.resolved.ref);

        // Start 2 -> runs candidate `plain` with source `.trial` (`from trial`).
        const r2 = try strategy.resolve(arena, .{
            .kind = .code,
            .project_trials = trials,
            .trial_db = db,
            .project_id = "proj-a",
        });
        try testing.expectEqual(ResolutionSource.trial, r2.resolved.source);
        try testing.expectEqual(StrategyRef{ .baked = .plain }, r2.resolved.ref);
        try testing.expectEqualStrings("trial", ResolutionSource.trial.label());
        const line2 = try format_resolved(arena, r2.resolved);
        try testing.expectEqualStrings(
            "strategy plain \xc2\xb7 kind code \xc2\xb7 from trial",
            line2,
        );

        // Start 3 -> normal baked default (lane).
        const r3 = try strategy.resolve(arena, .{
            .kind = .code,
            .project_trials = trials,
            .trial_db = db,
            .project_id = "proj-a",
        });
        try testing.expectEqual(ResolutionSource.baked_default, r3.resolved.source);
        try testing.expectEqual(StrategyRef{ .baked = .lane }, r3.resolved.ref);
    }

    // Phase 2: reopen DB (simulating server restart). Counter persists -> start 4 runs trial.
    {
        var refusal: store.Refusal = .{};
        var db = try store.open(.project, db_path, .read_write, &refusal);
        defer db.close();

        const r4 = try strategy.resolve(arena, .{
            .kind = .code,
            .project_trials = trials,
            .trial_db = db,
            .project_id = "proj-a",
        });
        try testing.expectEqual(ResolutionSource.trial, r4.resolved.source);
        try testing.expectEqual(StrategyRef{ .baked = .plain }, r4.resolved.ref);
        const line4 = try format_resolved(arena, r4.resolved);
        try testing.expectEqualStrings(
            "strategy plain \xc2\xb7 kind code \xc2\xb7 from trial",
            line4,
        );

        // Different project_id starts at its own counter (start 1 -> normal default).
        const r_other_proj = try strategy.resolve(arena, .{
            .kind = .code,
            .project_trials = trials,
            .trial_db = db,
            .project_id = "proj-b",
        });
        try testing.expectEqual(ResolutionSource.baked_default, r_other_proj.resolved.source);
        try testing.expectEqual(StrategyRef{ .baked = .lane }, r_other_proj.resolved.ref);
    }
}
