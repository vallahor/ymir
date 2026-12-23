//! What a page can use of the app: its data and its commands. A service knows no page.
const route = @import("titan").route;
const Services = @This();

/// The page of this load is gone. No page loads through a ticket yet.
pub fn cancel(_: *Services, _: route.Ticket) void {}
