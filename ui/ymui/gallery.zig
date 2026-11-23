//! The gallery: one screen with every component, its layers and its inputs. Tests run it in
//! both metric sets (golden frames and the conformance check), and a client can show it to
//! check a renderer by eye. Every element that a test reaches has a tag.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const component = @import("component.zig");
const layer = @import("layer.zig");
const scroll = @import("scroll.zig");
const text_input = @import("text_input.zig");

const Context = context.Context;
const Error = context.Error;
const TextBuffer = text_input.TextBuffer;

/// What the gallery's controls did, in order: the conformance check compares the lists.
pub const Action = enum(u8) {
    save,
    cancel,
    add,
    open_menu,
    close,
    copy,
    open_modal,
    modal_ok,
    modal_cancel,
    toast_close,
    submit,
    pick,
    wrap,
    compact,
    mode,
    name,
    notes,
};

pub const actions_max = 64;
pub const items_count = 20;
const modes = [_][]const u8{ "List", "Grid", "Tree" };

pub const Gallery = struct {
    wrap: bool = true,
    compact: bool = false,
    mode: u32 = 0,
    selected: u32 = 0,
    menu_open: bool = false,
    drag_demo: bool = false,
    copied: bool = false,
    modal_open: bool = false,
    toast: bool = true,
    name_bytes: [64]u8 = undefined,
    name_len: u32 = 0,
    notes_bytes: [256]u8 = undefined,
    notes_len: u32 = 0,
    actions: [actions_max]Action = undefined,
    actions_len: u32 = 0,

    pub fn log(gallery: *const Gallery) []const Action {
        return gallery.actions[0..gallery.actions_len];
    }

    fn act(gallery: *Gallery, action: Action) void {
        // The log keeps the first actions; a test has fewer.
        if (gallery.actions_len >= actions_max) return;
        gallery.actions[gallery.actions_len] = action;
        gallery.actions_len += 1;
    }

    pub fn run(gallery: *Gallery, ctx: *Context) Error!void {
        _ = try component.column_begin(ctx, @src(), .{
            .tag = "gallery",
            .width = .grow,
            .height = .grow,
            .padding_x = .sm,
            .padding_top = .sm,
            .padding_bottom = .sm,
            .gap = .sm,
            .fill = .background,
        });
        try gallery.title_row(ctx);
        try component.divider(ctx, @src(), .{});
        try gallery.buttons(ctx);
        if (gallery.drag_demo) try gallery.drag_section(ctx);
        _ = try component.row_begin(ctx, @src(), .{ .gap = .md });
        if (try component.toggle(ctx, @src(), "Wrap lines", &gallery.wrap, .{ .tag = "wrap" })) gallery.act(.wrap);
        if (try component.toggle(ctx, @src(), "Compact", &gallery.compact, .{ .tag = "compact" })) gallery.act(.compact);
        component.row_end(ctx);
        if (try component.segmented(ctx, @src(), &modes, &gallery.mode, .{ .tag = "mode" })) gallery.act(.mode);
        try gallery.inputs(ctx);
        try gallery.items(ctx);
        component.column_end(ctx);
        try gallery.layers(ctx);
    }

    fn title_row(gallery: *Gallery, ctx: *Context) Error!void {
        _ = try component.row_begin(ctx, @src(), .{ .width = .grow, .gap = .sm, .align_y = .center });
        _ = try element.label(ctx, @src(), "Gallery", .{ .role = .h2, .wrap = .none });
        try component.spacer(ctx, @src(), .none);
        _ = try element.box_begin(ctx, @src(), .{});
        if (try component.icon_button(ctx, @src(), .menu, .{ .tag = "menu", .on = gallery.menu_open })) {
            gallery.menu_open = !gallery.menu_open;
            gallery.act(.open_menu);
        }
        if (gallery.menu_open) {
            _ = try layer.layer_begin(ctx, @src(), .{
                .placement = .below,
                .card = .{ .tag = "menu_card", .direction = .column, .padding = .xs, .fill = .raised, .border = .thin, .radius = .round, .width = .{ .fixed = width_of(ctx, 16) } },
            });
            if (try component.list_item(ctx, @src(), "Copy", .{ .tag = "copy", .icon = .check })) {
                gallery.menu_open = false;
                gallery.act(.copy);
            }
            if (try component.list_item(ctx, @src(), "Open modal", .{ .tag = "open_modal" })) {
                gallery.menu_open = false;
                gallery.modal_open = true;
                gallery.act(.open_modal);
            }
            if (try component.list_item(ctx, @src(), "Drag and drop", .{ .tag = "show_drag" })) {
                gallery.menu_open = false;
                gallery.drag_demo = !gallery.drag_demo;
            }
            layer.layer_end(ctx);
        }
        element.box_end(ctx);
        if (try component.icon_button(ctx, @src(), .close, .{ .tag = "close" })) gallery.act(.close);
        component.row_end(ctx);
    }

    fn buttons(gallery: *Gallery, ctx: *Context) Error!void {
        _ = try component.row_begin(ctx, @src(), .{ .gap = .sm, .align_y = .center });
        if (try element.button(ctx, @src(), "Save", .{ .tag = "save" })) {
            gallery.toast = true;
            gallery.act(.save);
        }
        if (try element.button(ctx, @src(), "Cancel", .{ .tag = "cancel", .style = .subtle })) gallery.act(.cancel);
        _ = try element.button(ctx, @src(), "Off", .{ .tag = "off", .disabled = true });
        if (try component.icon_button(ctx, @src(), .plus, .{ .tag = "add" })) gallery.act(.add);
        component.row_end(ctx);
    }

    /// The gallery menu opens a payload source and a drop zone.
    fn drag_section(gallery: *Gallery, ctx: *Context) Error!void {
        const drag = @import("drag.zig");
        _ = try component.row_begin(ctx, @src(), .{ .gap = .md });
        const source = try element.box_begin(ctx, @src(), .{
            .fill = .raised,
            .tag = "drag_source",
        });
        _ = try element.label(ctx, @src(), "Drag tab", .{});
        element.box_end(ctx);
        const zone = try element.box_begin(ctx, @src(), .{ .fill = .surface, .tag = "drop_zone" });
        _ = try element.label(ctx, @src(), if (gallery.copied) "Copied" else "Drop here", .{});
        element.box_end(ctx);
        if (ctx.target_of(source)) |target| _ = drag.source(ctx, @src(), target, .tab, .both);
        if (ctx.target_of(zone)) |target| {
            if (drag.take(ctx, @src(), target, .tab) != null) gallery.copied = true;
        }
        if (ctx.drag.owner == source) {
            const point = ctx.drag.position;
            try drag.preview(ctx, @src(), .{
                .x = point.x,
                .y = point.y,
                .width = ctx.metrics.line,
                .height = ctx.metrics.line,
            }, .{ .fill = .accent, .tag = "drag_preview" });
        }
        component.row_end(ctx);
    }

    fn inputs(gallery: *Gallery, ctx: *Context) Error!void {
        var name: TextBuffer = .{ .bytes = &gallery.name_bytes, .len = gallery.name_len };
        const typed = try text_input.text_input(ctx, @src(), &name, .{ .tag = "name", .placeholder = "Name" });
        gallery.name_len = name.len;
        if (typed.changed) gallery.act(.name);
        if (typed.submitted) gallery.act(.submit);
        var notes: TextBuffer = .{ .bytes = &gallery.notes_bytes, .len = gallery.notes_len };
        const inset = ctx.metrics.space(.sm) + element.box_padding(&ctx.metrics, .xs, .thin);
        const reserved: f32 = @floatFromInt(2 * inset + ctx.metrics.border(.thin));
        const width = @max(1, ctx.metrics.size.width - reserved);
        const written = try text_input.text_input(ctx, @src(), &notes, .{
            .wrap_width = if (gallery.wrap) width else null,
            .tag = "notes",
            .multiline = true,
            .lines = 3,
            .placeholder = "Notes",
        });
        gallery.notes_len = notes.len;
        if (written.changed) gallery.act(.notes);
    }

    fn items(gallery: *Gallery, ctx: *Context) Error!void {
        const window = try scroll.scroll_list_begin(ctx, @src(), items_count, .{ .tag = "items", .rows = 4 });
        for (window.first..window.end) |index| {
            var text_bytes: [16]u8 = undefined;
            var tag_bytes: [16]u8 = undefined;
            const text = std.mem.print(&text_bytes, "Item {d}", .{index + 1}) catch unreachable;
            const tag = std.mem.print(&tag_bytes, "item_{d}", .{index + 1}) catch unreachable;
            const picked = try component.list_item(ctx, @src(), text, .{
                .key = .{ .number = index },
                .tag = tag,
                .selected = gallery.selected == index,
            });
            if (picked) {
                gallery.selected = @intCast(index);
                gallery.act(.pick);
            }
        }
        scroll.scroll_list_end(ctx);
    }

    fn layers(gallery: *Gallery, ctx: *Context) Error!void {
        if (gallery.toast) {
            _ = try layer.layer_begin(ctx, @src(), .{
                .layer = .toast,
                .occlusion = .except_scroll,
                .placement = .bottom_right,
                .card = .{ .tag = "toast", .direction = .row, .gap = .sm, .padding = .xs, .fill = .raised, .border = .thin, .radius = .round, .align_y = .center },
            });
            _ = try element.label(ctx, @src(), "Saved", .{ .wrap = .none });
            if (try component.icon_button(ctx, @src(), .close, .{ .tag = "toast_close" })) {
                gallery.toast = false;
                gallery.act(.toast_close);
            }
            layer.layer_end(ctx);
        }
        if (gallery.modal_open) {
            _ = try layer.layer_begin(ctx, @src(), .{
                .layer = .modal,
                .placement = .center,
                .backdrop = true,
                .card = .{ .tag = "modal", .direction = .column, .gap = .sm, .padding = .md, .fill = .surface, .border = .thin, .radius = .round },
            });
            _ = try element.label(ctx, @src(), "Discard the changes?", .{ .wrap = .none });
            _ = try component.row_begin(ctx, @src(), .{ .gap = .sm });
            if (try element.button(ctx, @src(), "OK", .{ .tag = "modal_ok" })) {
                gallery.modal_open = false;
                gallery.act(.modal_ok);
            }
            if (try element.button(ctx, @src(), "Cancel", .{ .tag = "modal_cancel", .style = .subtle })) {
                gallery.modal_open = false;
                gallery.act(.modal_cancel);
            }
            component.row_end(ctx);
            layer.layer_end(ctx);
        }
    }
};

/// A width of `columns` text columns: cells in a terminal, the advance of the ui text in pixels.
fn width_of(ctx: *const Context, columns: u16) f32 {
    const one = ctx.text_size(.ui, "m").width;
    return one * @as(f32, @floatFromInt(columns));
}
