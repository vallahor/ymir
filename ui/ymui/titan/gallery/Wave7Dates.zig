//! Gallery page for the date and time controls.

const Wave7Dates = @This();
const context = @import("ymui").context;
const calendar = @import("../controls/calendar.zig");
const picker = @import("../controls/date_picker.zig");
const time_field = @import("../controls/time_field.zig");
const element = @import("ymui").element;
const Context = context.Context;
const Error = context.Error;

const NOVEMBER: calendar.Date = .{ .year = 2026, .month = 11, .day = 23 };
const APPOINTMENT_FORMAT = picker.DatePattern.parse("%a, %d %b %Y") catch unreachable;

const APPOINTMENT_PRESETS: []const picker.Preset = &.{
    .{ .label = "November 23", .value = .{ .date = NOVEMBER } },
    .{ .label = "December 4", .value = .{ .date = .{ .year = 2026, .month = 12, .day = 4 } } },
};
const TRIP_PRESETS: []const picker.Preset = &.{.{
    .label = "First week of December",
    .value = .{ .date_time_range = .{
        .start = .{
            .date = .{ .year = 2026, .month = 12, .day = 1 },
            .time = .{ .hour = 9 },
        },
        .end = .{
            .date = .{ .year = 2026, .month = 12, .day = 7 },
            .time = .{ .hour = 17, .minute = 30 },
        },
    } },
}};

calendar_range: ?calendar.DateRange = .{
    .start = NOVEMBER,
    .end = .{ .year = 2026, .month = 12, .day = 4 },
},
trip: ?picker.DateTimeRange = null,
appointment: ?calendar.Date = NOVEMBER,
start: time_field.Time = .{ .hour = 14, .minute = 30 },
meeting: ?picker.DateTime = null,

pub fn draw(page: *Wave7Dates, ctx: *Context) Error!void {
    _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .gap = .md });
    defer ctx.close();
    _ = try element.label(ctx, @src(), "Date and time", .{ .role = .h2, .color = .strong });
    var view: calendar.CalendarOptions = .{ .initial_date = NOVEMBER, .months = .two };
    if (calendar.grid_size(&ctx.metrics, &view).width + 4 * ctx.metrics.gap(.md) >
        ctx.metrics.size.width) view.months = .one;
    _ = try picker.date_picker(ctx, @src(), &page.appointment, .{
        .tag = "wave7_date_picker",
        .placeholder = "Appointment date",
        .format = .{ .pattern = &APPOINTMENT_FORMAT },
        .presets = APPOINTMENT_PRESETS,
        .cleanable = true,
        .calendar = .{ .initial_date = NOVEMBER },
    });
    _ = try picker.date_time_picker(ctx, @src(), &page.meeting, .{
        .date = .{
            .tag = "wave8_meeting",
            .placeholder = "Meeting date and time",
            .cleanable = true,
            .calendar = .{ .initial_date = NOVEMBER },
        },
        .time = .{ .format = .hour_12, .default_time = .{ .hour = 14, .minute = 30 } },
    });
    _ = try picker.date_time_picker_range(ctx, @src(), &page.trip, .{
        .date = .{
            .tag = "wave8_trip_picker",
            .placeholder = "Trip dates and times",
            .cleanable = true,
            .calendar = view,
            .presets = TRIP_PRESETS,
        },
        .time = .{
            .start = .{ .default_time = .{ .hour = 9 } },
            .default_end = .{ .hour = 17, .minute = 30 },
        },
    });
    {
        _ = try element.box_begin(ctx, @src(), .{ .padding_bottom = .md });
        defer ctx.close();
        _ = try time_field.time_field(ctx, @src(), &page.start, .{
            .tag = "wave7_time_field",
            .format = .hour_12,
            .seconds = true,
        });
    }
    _ = try element.label(ctx, @src(), "Calendar · pick a start and end date", .{
        .color = .muted,
    });
    view.tag = "wave7_calendar";
    _ = try calendar.calendar_range(ctx, @src(), &page.calendar_range, view);
}
