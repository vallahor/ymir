//! What a page can use of the app: its data and its commands. A service knows no page.
const route = @import("titan").route;
const Services = @This();

/// The old screens, only while a frame draws.
screens: ?*@import("../legacy.zig").Screens = null,

/// The page of this load is gone. No page loads through a ticket yet.
pub fn cancel(_: *Services, _: route.Ticket) void {}
