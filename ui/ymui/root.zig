//! The ui layer shared by the TUI and the GUI. A renderer gives it the metrics and the events
//! of a frame; screens call the elements with tokens (spacing, borders, color tokens, text
//! roles); Clay computes the boxes in the renderer's unit; the frame ends as render commands
//! with our user data, which a renderer (cells, pixels or the testing recorder) draws. It
//! imports no server code: the clients use the wire.

const std = @import("std");

pub const clay = @import("clay.zig");
pub const metrics = @import("metrics.zig");
pub const event = @import("event.zig");
pub const command = @import("command.zig");
pub const id = @import("id.zig");
pub const state = @import("state.zig");
pub const context = @import("context.zig");
pub const element = @import("element.zig");
pub const renderer = @import("renderer.zig");
pub const cells = @import("cells.zig");
pub const testing = @import("testing.zig");

pub const Event = event.Event;
pub const EventList = event.EventList;
pub const Metrics = metrics.Metrics;
pub const Frame = command.Frame;
pub const Command = command.Command;
pub const Id = id.Id;
pub const Context = context.Context;
pub const begin = context.begin;
pub const end = context.end;
pub const dispatch = command.dispatch;
pub const box_begin = element.box_begin;
pub const box_end = element.box_end;
pub const label = element.label;
pub const button = element.button;

test {
    std.testing.refAllDecls(@This());
    _ = @import("frame_test.zig");
}
