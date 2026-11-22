//! The ui layer shared by the TUI and the GUI. A renderer gives it the events of a frame
//! (`event`); the screens are written once on top of it.

const std = @import("std");

pub const event = @import("event.zig");
pub const Event = event.Event;
pub const EventList = event.EventList;

test {
    std.testing.refAllDecls(@This());
}
