//! The profile editor on the Workers settings page.
const WorkerProfiles = @This();
const std = @import("std");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");
const model = @import("workers.zig");
const Error = ymui.context.Error || std.mem.Allocator.Error;
const Index = enum(u8) { _ };

config: model.Workers,
selected: Index = @fromBackingInt(0),
changed: bool = false,

pub fn init(gpa: std.mem.Allocator) WorkerProfiles {
    return .{ .config = .init(gpa) };
}

pub fn deinit(profiles: *WorkerProfiles) void {
    profiles.config.deinit();
    profiles.* = undefined;
}

pub fn draw(profiles: *WorkerProfiles, ctx: *ymui.Context) Error!void {
    const config = &profiles.config;
    if (config.profiles.items.len == 0) try model.defaults(config);
    std.debug.assert(config.profiles.items.len <= model.PROFILES_MAX);
    const narrow = ctx.metrics.size.width < 640 * ctx.metrics.line / 20;
    try controls.section_header(ctx, @src(), "Worker profiles", .{});
    try profiles.pills(ctx, narrow);
    const selected = @backingInt(profiles.selected);
    if (try controls.text_button(ctx, @src(), "Duplicate", .{
        .tag = "worker_profile_duplicate",
        .style = .filled,
        .disabled = config.profiles.items.len == model.PROFILES_MAX,
    })) {
        const next = try model.profile_copy(config, selected);
        profiles.selected = @fromBackingInt(@as(u8, @intCast(next)));
        profiles.changed = true;
        ctx.refresh(@src());
    }
    try routes(ctx, &config.profiles.items[@backingInt(profiles.selected)].routes);
}

fn pills(profiles: *WorkerProfiles, ctx: *ymui.Context, narrow: bool) Error!void {
    const items = profiles.config.profiles.items;
    _ = try ymui.box_begin(ctx, @src(), .{
        .direction = if (narrow or items.len > 4) .column else .row,
        .width = .grow,
        .gap = .xs,
        .padding_bottom = .sm,
    });
    defer ymui.box_end(ctx);
    for (items, 0..) |profile, at| {
        const index: Index = @fromBackingInt(@as(u8, @intCast(at)));
        var buffer: [32]u8 = undefined;
        const tag = std.mem.print(&buffer, "worker_profile_{d}", .{at}) catch unreachable;
        if (try controls.text_button(ctx, @src(), profile.name, .{
            .key = .{ .number = at },
            .tag = tag,
            .kind = .profile,
            .size = if (narrow) .medium else .default,
            .on = profiles.selected == index,
        })) {
            profiles.selected = index;
            ctx.refresh(@src());
        }
    }
}

fn routes(ctx: *ymui.Context, values: *const model.Routes) Error!void {
    for (std.enums.values(model.Role)) |role| {
        const route = values.get(role);
        const value = if (route.model.len == 0) "Agent default" else route.model;
        _ = try controls.settings_row_begin(ctx, @src(), .{
            .key = .{ .number = @backingInt(role) },
            .title = switch (role) {
                .main => "Main",
                .worker => "Worker",
                .scout => "Scout",
                .researcher => "Researcher",
                .reviewer => "Reviewer",
                .planner => "Planner",
                .oracle => "Oracle",
            },
            .description = route.fallback,
        });
        _ = try ymui.label(ctx, @src(), value, .{ .role = .small });
        controls.settings_row_end(ctx);
    }
}
