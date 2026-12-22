//! The ui layer shared by the TUI and the GUI. A renderer gives it the metrics and the events
//! of a frame; screens call the elements with tokens (spacing, borders, color tokens, text
//! roles); Levi computes the boxes in the renderer's unit; the frame ends as render commands
//! with our user data, which a renderer (cells, pixels or the testing recorder) draws. It
//! imports no server code: the clients use the wire.

const std = @import("std");

pub const layout_types = @import("layout_types.zig");
pub const levi_frame = @import("levi_frame.zig");
pub const metrics = @import("metrics.zig");
pub const hit_area = @import("hit_area.zig");
pub const event = @import("event.zig");
pub const command = @import("command.zig");
pub const file_icon = @import("file_icon.zig");
pub const a11y = @import("a11y.zig");
pub const id = @import("id.zig");
pub const context = @import("context.zig");
pub const element = @import("element.zig");
pub const elements = @import("elements.zig");
pub const style = @import("style.zig");
pub const themes = @import("themes.zig");
pub const focus = @import("focus.zig");
pub const drag = @import("drag.zig");
pub const layer = @import("layer.zig");
pub const animation = @import("animation.zig");
pub const anim_step = animation.anim_step;
pub const spin_angle = animation.spin_angle;
pub const component = @import("component.zig");
pub const text_edit = @import("text_edit.zig");
pub const WordEditMode = text_edit.WordEditMode;
pub const text_wrap = @import("text_wrap.zig");
pub const bidi = @import("bidi.zig");
pub const uax14 = @import("uax14.zig");
pub const styled_label = @import("styled_label.zig");
pub const view = @import("view.zig");
pub const subtree_cache = @import("subtree_cache.zig");
pub const measured_list = @import("measured_list.zig");
pub const scroll = @import("scroll.zig");
pub const selection = @import("selection.zig");
pub const markdown = @import("ymir_client").markdown;
pub const renderer = @import("renderer.zig");
pub const cells = @import("cells.zig");
pub const Canvas = @import("canvas.zig");
pub const canvas = Canvas;
pub const CanvasOptions = Canvas.CanvasOptions;
pub const canvas_begin = Canvas.canvas_begin;
pub const canvas_end = Canvas.canvas_end;
pub const capture = @import("capture.zig");
pub const images = @import("image.zig");
pub const image = images.image;
pub const zones = @import("zones.zig");
pub const state = @import("state.zig");
pub const testing = @import("testing.zig");
pub const sim = @import("sim.zig");
pub const conformance = @import("conformance.zig");

pub const Event = event.Event;
pub const EventList = event.EventList;
pub const Metrics = metrics.Metrics;
pub const Frame = command.Frame;
pub const ScrollHint = command.ScrollHint;
pub const ScrollHints = command.ScrollHints;
pub const Command = command.Command;
pub const Id = id.Id;
pub const Context = context.Context;
pub const CopyError = context.CopyError;
pub const CopyFailure = context.CopyFailure;
pub const ImageId = command.ImageId;
pub const Overlay = layer.Overlay;
pub const begin = context.begin;
pub const end = context.end;
pub const dispatch = command.dispatch;
pub const box_begin = element.box_begin;
pub const box_end = element.box_end;
pub const label = element.label;
pub const row_begin = component.row_begin;
pub const row_end = component.row_end;
pub const column_begin = component.column_begin;
pub const column_end = component.column_end;
pub const spacer = component.spacer;
pub const divider = component.divider;
pub const list_item = component.list_item;

test {
    std.testing.refAllDecls(@This());
    _ = @import("canvas_test.zig");
    _ = @import("image_test.zig");
    _ = @import("levi_frame_test.zig");
    _ = @import("styled_label_test.zig");
    _ = @import("selection.zig");
    _ = @import("levi_frame.zig");
    _ = @import("subtree_cache.zig");
}
