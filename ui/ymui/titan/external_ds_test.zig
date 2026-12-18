//! A design system outside Titan: AcmeDS adds a color role, a button variant and a custom
//! component (ActionCard) that composes Badge, Toggle and Button with its own keyed state.
//! It uses only the public Titan API and needs no Titan edit.

const std = @import("std");
const ymui = @import("ymui");
const titan = @import("root.zig");

const tokens = titan.tokens;

const AcmeDS = struct {
    pub const ExtraColorRole = enum(u8) { glow };
    pub const ButtonVariant = enum(u8) { primary, secondary, elevated_glow };
    pub const BadgeVariant = enum(u8) { info, hot };
    pub const default_button_variant: ButtonVariant = .primary;
    pub const theme_extension_namespace = "acme";

    pub const CardVariant = enum(u8) { standard };
    pub const CardPart = enum(u8) { root, header, actions };
    pub const CardRecipe = titan.Recipe(ExtraColorRole, CardVariant, tokens.ControlSize, CardPart);

    pub fn derive_extra_colors(core: *const tokens.CompiledTheme) std.EnumArray(
        ExtraColorRole,
        tokens.Rgba,
    ) {
        return .init(.{ .glow = tokens.mix(core.color(.accent_bg), core.color(.ink), 35) });
    }

    pub fn button_recipe() titan.recipes.ButtonRecipe(ExtraColorRole, ButtonVariant) {
        var r = titan.recipes.default_button_for(ExtraColorRole, ButtonVariant);
        const glow = r.variants.getPtr(.elevated_glow);
        glow.set(
            .root,
            .{
                .fill = .{ .extra = .glow },
                .border_color = .{ .extra = .glow },
                .shadow = .raised,
            },
        );
        glow.set(.label, .{ .text_color = .{ .core = .ink_on_accent } });
        return r;
    }

    pub fn badge_recipe() titan.recipes.BadgeRecipe(ExtraColorRole, BadgeVariant) {
        var r = titan.recipes.default_badge_for(ExtraColorRole, BadgeVariant);
        r.variants.getPtr(.info).set(.root, .{ .fill = .{ .core = .neutral_bg } });
        r.variants.getPtr(.hot).set(.root, .{ .fill = .{ .extra = .glow } });
        return r;
    }

    pub const CustomRecipes = struct {
        pub fn action_card() CardRecipe {
            var r: CardRecipe = .{};
            r.base.set(.root, .{
                .fill = .{ .core = .surface },
                .border = .thin,
                .border_color = .{ .core = .border_default },
                .radius = .lg,
                .pad_x = .{ .token = .md },
                .pad_y = .{ .token = .md },
                .gap = .{ .token = .sm },
                .layout = .{ .direction = .column },
            });
            r.base.set(.header, .{ .gap = .{ .token = .sm }, .layout = .{ .direction = .row } });
            r.base.set(.actions, .{ .gap = .{ .token = .sm }, .layout = .{ .direction = .row } });
            return r;
        }
    };
};

const Acme = titan.With(AcmeDS);

const ActionCard = struct {
    pub const Response = union(enum) {
        idle,
        armed_changed: bool,
        launched: u32,
    };

    const Memory = struct {
        armed: bool = false,
        launches: u32 = 0,
    };

    pub const Options = struct {
        title: []const u8,
        key: ymui.id.Key = .none,
    };

    pub fn show(
        cx: *Acme.Context,
        src: std.builtin.SourceLocation,
        options: Options,
    ) titan.parts.Error!Response {
        const id = try cx.core.make_id(src, options.key);
        const root = cx.resolve_custom(.action_card, .standard, .md, .{}, .root, null);
        try cx.core.open_box(
            id,
            &root,
            .{ .semantic = .group, .accessible_label = options.title, .tag = "action_card" },
        );
        cx.record(id, "action_card", "standard", .md, .{}, "root", &root);
        try cx.core.push_element_scope(id);
        const memory = try cx.use_state(Memory, .{});
        var response: Response = .idle;

        const header = cx.resolve_custom(.action_card, .standard, .md, .{}, .header, null);
        _ = try cx.core.open_part(@src(), .none, &header);
        _ = try Acme.Badge.show(cx, @src(), .{
            .label = if (memory.armed) "hot" else "info",
            .variant = if (memory.armed) .hot else .info,
            .size = .sm,
        });
        const armed = try Acme.Toggle.show(cx, @src(), .{
            .label = "Armed",
            .value = &memory.armed,
        });
        if (armed == .changed) {
            response = .{ .armed_changed = memory.armed };
        }
        cx.core.close_box();

        const actions = cx.resolve_custom(.action_card, .standard, .md, .{}, .actions, null);
        _ = try cx.core.open_part(@src(), .none, &actions);
        const launch = try Acme.Button.show(cx, @src(), .{
            .label = "Launch",
            .variant = .elevated_glow,
            .disabled = !memory.armed,
        });
        if (launch == .pressed) {
            memory.launches += 1;
            response = .{ .launched = memory.launches };
        }
        _ = try Acme.Button.show(cx, @src(), .{ .label = "Details" });
        cx.core.close_box();

        cx.core.pop_element_scope(id);
        cx.core.close_box();
        return response;
    }
};

const App = struct {
    runtime: *titan.Runtime,
    theme: *const Acme.Theme,
    io: ?std.Io = null,
    last: ActionCard.Response = .idle,
    metrics: titan.recipe.RecipeMetrics = .{},

    pub fn run(app: *App, ctx: *ymui.Context) titan.parts.Error!void {
        var frame = app.runtime.begin_frame(ctx, app.io);
        var cx = Acme.context(&frame, app.theme);
        app.last = try ActionCard.show(&cx, @src(), .{ .title = "Rocket" });
        app.metrics = app.runtime.end_frame();
    }
};

test "titan: external design system adds a color, a variant and a composed component" {
    const gpa = std.testing.allocator;
    var runtime: titan.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    const theme = try Acme.Theme.compile(&.{}, .{});
    var app: App = .{ .runtime = &runtime, .theme = &theme };
    var h: titan.testing.TestHarness(App) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);

    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.group, "Rocket")));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.status, "info")));
    try h.expect(.by_role(.toggle, "Armed"), .{ .on = false }, null);
    try h.expect(.by_role(.button, "Launch"), .{ .disabled = true }, null);

    // The new variant draws the new color role, and the inspector names it.
    const glow = theme.extra_colors.get(.glow);
    const launch = for (runtime.inspector.items()) |entry| {
        const is_glow = std.mem.eql(u8, entry.variant, "elevated_glow");
        if (is_glow and std.mem.eql(u8, entry.part, "root")) break entry;
    } else return error.TestExpectedLaunchRecord;
    try std.testing.expectEqualStrings("glow", launch.fill_token);
    try std.testing.expect(tokens.rgba_eql(glow, launch.fill));
    // The default variant of AcmeDS is primary.
    var details_variant: []const u8 = "";
    for (runtime.inspector.items()) |entry| {
        if (std.mem.eql(u8, entry.component, "button") and !std.mem.eql(
            u8,
            entry.variant,
            "elevated_glow",
        )) {
            details_variant = entry.variant;
        }
    }
    try std.testing.expectEqualStrings("primary", details_variant);

    _ = try h.click(&app, .by_role(.toggle, "Armed"));
    _ = try h.settle(&app);
    try h.expect(.by_role(.toggle, "Armed"), .{ .on = true }, null);
    try h.expect(.by_role(.button, "Launch"), .{ .disabled = false }, null);
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.status, "hot")));

    _ = try h.click(&app, .by_role(.button, "Launch"));
    try std.testing.expectEqual(ActionCard.Response{ .launched = 1 }, app.last);
    _ = try h.settle(&app);

    // The inspector lists the card memory, the toggle value and the button press counts.
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try titan.inspector.dump_state(&runtime.store, &writer);
    const dump = writer.buffered();
    try std.testing.expect(std.mem.find(u8, dump, "Memory") != null);
    try std.testing.expect(std.mem.find(u8, dump, "base.toggle.Toggle") != null);
    try std.testing.expectEqual(4, runtime.store.live_count());
}

test "titan: external design system frames match a cold render and do not allocate" {
    const gpa = std.testing.allocator;
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    var runtime: titan.Runtime = try .init(failing.allocator(), .{});
    defer runtime.deinit(failing.allocator());
    const theme = try Acme.Theme.compile(&.{}, .{});
    var app: App = .{ .runtime = &runtime, .theme = &theme, .io = std.testing.io };
    var h: titan.testing.TestHarness(App) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);

    // Steady state: no Titan allocation; any allocation now fails the frame.
    const allocations = failing.allocations;
    failing.fail_index = failing.alloc_index;
    const FRAMES: u32 = 64;
    var lookups: u64 = 0;
    var recipe_ns: u64 = 0;
    for (0..FRAMES) |_| {
        _ = try h.frame(&app);
        lookups += app.metrics.lookups;
        recipe_ns += app.metrics.recipe_ns;
    }
    try std.testing.expectEqual(allocations, failing.allocations);
    try std.testing.expect(lookups > 0);
    std.debug.print("titan recipe resolution: {d} lookups/frame, {d} ns/frame, {d} ns/lookup\n", .{
        @divTrunc(lookups, FRAMES),
        @divTrunc(recipe_ns, FRAMES),
        @divTrunc(recipe_ns, lookups),
    });

    // A fresh runtime draws the same frame as the warm one.
    var cold_runtime: titan.Runtime = try .init(gpa, .{});
    defer cold_runtime.deinit(gpa);
    var cold_app: App = .{ .runtime = &cold_runtime, .theme = &theme };
    var cold: titan.testing.TestHarness(App) = try .init(gpa, .{});
    defer cold.deinit();
    _ = try cold.settle(&cold_app);
    const warm_frame = try h.frame(&app);
    const cold_frame = try cold.frame(&cold_app);
    var diag: titan.testing.diagnostics.Diagnostics = .{};
    try titan.testing.oracle.expect_equivalent(
        .{ .frame = &warm_frame, .ctx = h.ctx, .snapshot = &h.snapshot },
        .{ .frame = &cold_frame, .ctx = cold.ctx, .snapshot = &cold.snapshot },
        .{},
        &diag,
    );
}
