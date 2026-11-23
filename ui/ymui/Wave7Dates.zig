//! Gallery page for the date and time controls.

const Wave7Dates = @This();
const context = @import("context.zig");
const calendar = @import("calendar.zig");
const picker = @import("date_picker.zig");
const time_field = @import("time_field.zig");
const element = @import("element.zig");
const Context = context.Context;
const Error = context.Error;

month_day: ?calendar.Date = .{ .year = 2026, .month = 11, .day = 23 },
appointment: ?calendar.Date = null,
start: time_field.Time = .{ .hour = 14, .minute = 30 },

pub fn draw(page: *Wave7Dates, ctx: *Context) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .gap = .md });
    defer ctx.close();
    _ = try element.label(ctx, @src(), "Date and time", .{ .role = .h2, .color = .strong });
    _ = try picker.date_picker(ctx, @src(), &page.appointment, .{
        .tag = "wave7_date_picker",
        .placeholder = "Appointment date",
        .cleanable = true,
        .calendar = .{ .initial_date = .{ .year = 2026, .month = 11, .day = 23 } },
    });
    _ = try time_field.time_field(ctx, @src(), &page.start, .{
        .tag = "wave7_time_field",
        .format = .hour_12,
        .seconds = true,
    });
    _ = try element.label(ctx, @src(), "Calendar · weekdays only", .{ .color = .muted });
    _ = try calendar.calendar(ctx, @src(), &page.month_day, .{
        .tag = "wave7_calendar",
        .weekdays_only = true,
    });
}
