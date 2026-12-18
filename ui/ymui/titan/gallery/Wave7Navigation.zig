//! Compact wave 7 widgets, drawn at the gallery body origin.

const context = @import("ymui").context;
const element = @import("ymui").element;
const avatar = @import("../content/avatar.zig");
const breadcrumbs = @import("../shell/breadcrumbs.zig");
const pagination = @import("../containers/pagination.zig");
const rating = @import("../controls/rating.zig");
const stepper = @import("../controls/stepper.zig");
const Wave7Navigation = @This();
const Context = context.Context;
const Error = context.Error;

page_index: u32 = 5,
path_index: u32 = 2,
stars: u8 = 3,
step: u32 = 1,

const PEOPLE: []const avatar.Person = &.{
    .{ .initials = "AM", .name = "Amina" },
    .{ .initials = "JT", .name = "Jun" },
    .{ .name = "Guest" },
    .{ .initials = "RS", .name = "Rosa" },
    .{ .initials = "PA", .name = "Priya" },
};
const PATH: []const breadcrumbs.Part = &.{
    .{ .label = "Workspace" },
    .{ .label = "Projects" },
    .{ .label = "Release" },
};
const STEPS: []const stepper.Step = &.{
    .{ .label = "Plan" },
    .{ .label = "Review" },
    .{ .label = "Publish", .disabled = true },
};

pub fn draw(page: *Wave7Navigation, ctx: *Context) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .gap = .sm });
    defer ctx.close();
    _ = try element.label(ctx, @src(), "People and navigation", .{ .role = .h2 });
    try avatar.avatar_group(ctx, @src(), PEOPLE, .{ .limit = 3 });
    if (try breadcrumbs.breadcrumbs(ctx, @src(), PATH[0 .. page.path_index + 1], .{})) |picked| {
        page.path_index = picked;
        ctx.refresh(@src());
    }
    _ = try pagination.pagination(ctx, @src(), &page.page_index, 12, .{});
    _ = try rating.rating(ctx, @src(), &page.stars, .{});
    _ = try stepper.stepper(ctx, @src(), &page.step, STEPS, .{ .interactive = true });
}
