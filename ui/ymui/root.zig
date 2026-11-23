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
pub const style = @import("style.zig");
pub const themes = @import("themes.zig");
pub const focus = @import("focus.zig");
pub const drag = @import("drag.zig");
pub const layer = @import("layer.zig");
pub const animation = @import("animation.zig");
pub const anim_step = animation.anim_step;
pub const spin_angle = animation.spin_angle;
pub const component = @import("component.zig");
pub const settings_row = @import("settings_row.zig");
pub const field = @import("field.zig");
pub const text_input = @import("text_input.zig");
pub const text_edit = @import("text_edit.zig");
pub const view = @import("view.zig");
pub const measured_list = @import("measured_list.zig");
pub const scroll = @import("scroll.zig");
pub const text_wrap = @import("text_wrap.zig");
pub const toast_card = @import("toast_card.zig");
pub const gallery = @import("gallery.zig");
pub const GalleryKit = @import("gallery_kit.zig");
pub const renderer = @import("renderer.zig");
pub const cells = @import("cells.zig");
pub const capture = @import("capture.zig");
pub const testing = @import("testing.zig");
pub const conformance = @import("conformance.zig");
pub const buttons = @import("buttons.zig");
pub const badges = @import("badge.zig");
pub const progress = @import("progress.zig");

pub const Event = event.Event;
pub const EventList = event.EventList;
pub const Metrics = metrics.Metrics;
pub const Frame = command.Frame;
pub const ScrollHint = command.ScrollHint;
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
pub const row_begin = component.row_begin;
pub const row_end = component.row_end;
pub const column_begin = component.column_begin;
pub const column_end = component.column_end;
pub const spacer = component.spacer;
pub const divider = component.divider;
pub const icon_button = component.icon_button;
pub const list_item = component.list_item;
pub const toggle = component.toggle;
pub const segmented = component.segmented;
pub const settings_row_begin = settings_row.settings_row_begin;
pub const settings_row_end = settings_row.settings_row_end;
pub const section_header = settings_row.section_header;
pub const page_column_begin = settings_row.page_column_begin;
pub const page_column_end = settings_row.page_column_end;
pub const field_begin = field.field_begin;
pub const field_end = field.field_end;
pub const layer_begin = layer.layer_begin;
pub const layer_end = layer.layer_end;
pub const tooltip = @import("tooltip.zig").request;
pub const tooltip_styled = @import("tooltip.zig").request_styled;
pub const checkbox = @import("checkbox.zig").checkbox;
pub const radio_group = @import("radio.zig").radio_group;
pub const select = @import("select.zig").select;
pub const combobox = @import("select.zig").combobox;
pub const icon_only = buttons.icon_only;
pub const badge = badges.badge;
pub const kbd = badges.kbd;
pub const spinner = progress.spinner;
pub const progress_bar = progress.progress_bar;
pub const slider = @import("slider.zig").slider;
pub const slider_int = @import("slider.zig").slider_int;
pub const range_slider = @import("slider.zig").range_slider;
pub const SliderOptions = @import("slider.zig").SliderOptions;
pub const SliderIntOptions = @import("slider.zig").SliderIntOptions;
pub const RangeSliderOptions = @import("slider.zig").RangeSliderOptions;
pub const number_input = @import("number_input.zig").number_input;
pub const NumberInputOptions = @import("number_input.zig").NumberInputOptions;

test {
    std.testing.refAllDecls(@This());
    _ = @import("frame_test.zig");
    _ = @import("view_test.zig");
    _ = @import("capture_test.zig");
    _ = @import("component_test.zig");
    _ = @import("text_input_test.zig");
    _ = @import("gallery_test.zig");
    _ = @import("popup_drag_test.zig");
    _ = @import("themes_test.zig");
    _ = @import("checkbox_test.zig");
    _ = @import("radio_test.zig");
    _ = @import("select_test.zig");
    _ = @import("buttons_test.zig");
    _ = @import("badge_test.zig");
    _ = @import("progress_test.zig");
    _ = @import("slider_test.zig");
    _ = @import("number_input_test.zig");
}
