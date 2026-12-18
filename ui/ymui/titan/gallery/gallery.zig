//! The gallery: one screen with every component, its layers and its inputs. Tests run it in
//! both metric sets (golden frames and the conformance check), and a client can show it to
//! check a renderer by eye. Every element that a test reaches has a tag.

const std = @import("std");
const IconButton = @import("../controls/icon_button.zig");
const Button = @import("../controls/kit_button.zig");

const context = @import("ymui").context;
const element = @import("ymui").element;
const component = @import("ymui").component;
const Segmented = @import("../controls/segmented.zig");
const Toggle = @import("../controls/kit_toggle.zig");
const SectionHeader = @import("../controls/section_header.zig");
const layer = @import("ymui").layer;
const elements = @import("ymui").elements;
const toast_card = @import("../overlays/toast_card.zig");
const measured_list = @import("ymui").measured_list;
const view = @import("ymui").view;
const scroll = @import("ymui").scroll;
const TextField = @import("../controls/text_field.zig");
const Editor = @import("../controls/editor.zig");
const GalleryKit = @import("gallery_kit.zig");

const Context = context.Context;
const Error = context.Error;
const TextBuffer = TextField.TextBuffer;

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
    switch_rows,
};

pub const actions_max = 64;
pub const items_count = 20;
const modes = [_][]const u8{ "List", "Grid", "Tree" };

pub const Gallery = struct {
    /// A kit page instead of the main screen.
    kit: GalleryKit = .{},
    wrap: bool = true,
    compact: bool = false,
    mode: u32 = 0,
    selected: u32 = 0,
    retained_rows: bool = false,
    row_layouts: measured_list.LayoutCache(8) = .{},
    menu_open: bool = false,
    drag_demo: bool = false,
    copied: bool = false,
    modal_open: bool = false,
    inspection_open: bool = false,
    inspection_clock: ?std.Io = null,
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
        if (gallery.kit.page != .none) return gallery.kit.run(ctx);
        const clock = ctx.options.zone_io;
        if (gallery.inspection_open and clock == null) {
            ctx.options.zone_io = gallery.inspection_clock;
        }
        defer ctx.options.zone_io = clock;
        const pixel = ctx.metrics.unit == .pixel;
        _ = try component.column_begin(ctx, @src(), .{
            .tag = "gallery",
            .width = .grow,
            .height = .grow,
            .padding = if (pixel) .section_pad else .sm,
            .gap = if (pixel) .toolbar_pad else .sm,
            .fill = .background,
        });
        try gallery.title_row(ctx);
        try SectionHeader.new("Controls").show(ctx, @src());
        try gallery.buttons(ctx);
        if (gallery.drag_demo) try gallery.drag_section(ctx);
        _ = try component.row_begin(ctx, @src(), gallery_row(ctx, 36));
        if (try Toggle.draw(ctx, @src(), "Wrap lines", &gallery.wrap, .{
            .tag = "wrap",
        })) gallery.act(.wrap);
        if (try component.checkbox(ctx, @src(), "Compact", &gallery.compact, .{
            .tag = "compact",
        })) gallery.act(.compact);
        component.row_end(ctx);
        if (try Segmented.new(&gallery.mode, &modes)
            .tag("mode")
            .show(ctx, @src())) gallery.act(.mode);
        try gallery.inputs(ctx);
        if (gallery.retained_rows) try gallery.measured_items(ctx) else try gallery.items(ctx);
        gallery.row_layouts.end_frame();
        component.column_end(ctx);
        try gallery.layers(ctx);
        if (gallery.inspection_open) try gallery.inspection(ctx);
    }

    /// A small tree for capture and diff: a typed counter, named controls and a text leaf.
    fn inspection(gallery: *Gallery, ctx: *Context) Error!void {
        const card = try layer.Overlay.new()
            .layer(.modal)
            .placement(.center)
            .backdrop()
            .card(.{
                .semantic = .group,
                .accessible_label = "Inspection",
                .tag = "inspection",
                .direction = .column,
                .padding = .sm,
                .fill = .raised,
            })
            .begin(ctx, @src());
        const count = try ctx.state(u32, card, 0, 0);
        _ = try element.label(ctx, @src(), "Element inspection", .{ .role = .h2 });
        if (try Button.wide(ctx, @src(), "Increment", .{ .tag = "increment" })) {
            count.* +|= 1;
        }
        var bytes: [32]u8 = undefined;
        const value = std.mem.print(&bytes, "Count: {d}", .{count.*}) catch unreachable;
        _ = try element.label(ctx, @src(), value, .{ .tag = "count" });
        if (try Toggle.draw(ctx, @src(), "Log refresh", &ctx.options.log_refresh, .{})) {
            ctx.refresh(@src());
        }
        _ = try Toggle.draw(ctx, @src(), "Log match refusals", &ctx.options.log_match, .{});
        for (ctx.build_zones.rows(), 0..) |zone, i| {
            var line: [128]u8 = undefined;
            const src = zone.source;
            const text = std.mem.print(&line, "{s}:{d}:{d}  {d} ns", .{
                src.fn_name, src.line, src.column, zone.ns,
            }) catch "Build zone";
            _ = try element.label(ctx, @src(), text, .{ .key = .{ .number = i } });
        }
        if (try Button.wide(ctx, @src(), "Close", .{ .tag = "inspect_close" })) {
            gallery.inspection_open = false;
            ctx.refresh(@src());
        }
        layer.Overlay.end(ctx);
    }

    fn title_row(gallery: *Gallery, ctx: *Context) Error!void {
        _ = try component.row_begin(ctx, @src(), gallery_row(ctx, 40));
        _ = try element.label(ctx, @src(), "Gallery", .{ .role = .h2, .wrap = .none });
        try component.spacer(ctx, @src(), .none);
        _ = try element.box_begin(ctx, @src(), .{});
        if (try IconButton.button(ctx, @src(), .menu, .{
            .size = .medium,
            .tag = "menu",
            .on = gallery.menu_open,
            .tooltip_text = "Menu",
        })) {
            gallery.menu_open = !gallery.menu_open;
            gallery.act(.open_menu);
        }
        if (gallery.menu_open) {
            _ = try layer.Overlay.new()
                .placement(.below)
                .card(.{
                    .tag = "menu_card",
                    .direction = .column,
                    .padding = .sm,
                    .fill = .surface,
                    .border_color = .border_focus,
                    .border = .thin,
                    .radius = .card,
                    .width = .{ .fixed = if (ctx.metrics.unit == .pixel)
                        240 * ctx.metrics.line / 20
                    else
                        width_of(ctx, 18) },
                })
                .begin(ctx, @src());
            if (try component.menu_item(ctx, @src(), "Copy", "Enter", .{ .tag = "copy" })) {
                gallery.menu_open = false;
                gallery.act(.copy);
            }
            if (try component.menu_item(ctx, @src(), "Open modal", "", .{ .tag = "open_modal" })) {
                gallery.menu_open = false;
                gallery.modal_open = true;
                gallery.act(.open_modal);
            }
            if (try component.menu_item(ctx, @src(), "Drag and drop", "", .{
                .tag = "show_drag",
            })) {
                gallery.menu_open = false;
                gallery.drag_demo = !gallery.drag_demo;
            }
            const rows_label = if (gallery.retained_rows) "Item list" else "Retained rows";
            if (try component.menu_item(ctx, @src(), rows_label, "", .{ .tag = "switch_rows" })) {
                gallery.menu_open = false;
                gallery.retained_rows = !gallery.retained_rows;
                gallery.act(.switch_rows);
            }
            if (try component.menu_item(ctx, @src(), "Inspect", "", .{ .tag = "inspect" })) {
                gallery.menu_open = false;
                gallery.inspection_open = true;
                // The menu is already in this layout. Drop it before the inspector settles.
                ctx.refresh(@src());
            }
            layer.Overlay.end(ctx);
        }
        element.box_end(ctx);
        if (try IconButton.button(ctx, @src(), .close, .{
            .size = .medium,
            .tag = "close",
        })) gallery.act(.close);
        component.row_end(ctx);
    }

    fn buttons(gallery: *Gallery, ctx: *Context) Error!void {
        const zone = ctx.zone_begin(@src());
        defer ctx.zone_end(zone);
        _ = try component.row_begin(ctx, @src(), gallery_row(ctx, 36));
        if (try Button.wide(ctx, @src(), "Save", .{ .tag = "save", .variant = .secondary })) {
            gallery.toast = true;
            gallery.act(.save);
        }
        if (try Button.wide(ctx, @src(), "Cancel", .{ .tag = "cancel", .variant = .subtle }))
            gallery.act(.cancel);
        _ = try Button.wide(ctx, @src(), "Off", .{
            .tag = "off",
            .variant = .secondary,
            .disabled = true,
        });
        if (try IconButton.button(ctx, @src(), .plus, .{
            .size = .medium,
            .tag = "add",
        })) gallery.act(.add);
        component.row_end(ctx);
    }

    /// The gallery menu opens a payload source and a drop zone.
    fn drag_section(gallery: *Gallery, ctx: *Context) Error!void {
        const drag = @import("ymui").drag;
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
        const typed = try TextField.new(.none).value(&name)
            .tag("name")
            .placeholder("Name")
            .show(ctx, @src());
        gallery.name_len = name.len;
        if (typed.changed) gallery.act(.name);
        if (typed.submitted) gallery.act(.submit);
        var notes: TextBuffer = .{ .bytes = &gallery.notes_bytes, .len = gallery.notes_len };
        const root_pad = ctx.metrics.space(if (ctx.metrics.unit == .pixel) .section_pad else .sm);
        const inset = root_pad + element.box_padding(&ctx.metrics, .text_pad, .hairline);
        const reserved: f32 = @floatFromInt(2 * inset + ctx.metrics.border(.thin));
        const width = @max(1, ctx.metrics.size.width - reserved);
        const written = try Editor.new(.none).value(&notes)
            .wrap_width(if (gallery.wrap) width else null)
            .tag("notes")
            .lines(3)
            .placeholder("Notes")
            .show(ctx, @src());
        gallery.notes_len = notes.len;
        if (written.changed) gallery.act(.notes);
    }

    fn items(gallery: *Gallery, ctx: *Context) Error!void {
        const zone = ctx.zone_begin(@src());
        defer ctx.zone_end(zone);
        const window = try scroll.scroll_list_begin(ctx, @src(), items_count, .{
            .tag = "items",
            .rows = 4,
            .row_height = if (ctx.metrics.unit == .pixel) 32 * ctx.metrics.line / 20 else null,
        });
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

    fn measured_items(gallery: *Gallery, ctx: *Context) Error!void {
        const count = 300;
        const lines = 4;
        const scroll_window = try scroll.scroll_list_begin(ctx, @src(), count, .{
            .tag = "retained_rows",
            .rows = lines,
            // In expanded mode the last pair takes three lines; its predecessor takes two.
            .measured = .{
                .last_first = count - @as(u32, if (gallery.compact) lines else 2),
                .reveal_first = 0,
            },
        });
        defer scroll.scroll_list_end(ctx);
        var model: RowModel = .{
            .view_id = scroll_window.id,
            .line = ctx.metrics.line,
            .compact = gallery.compact,
        };
        const padding: f32 = @floatFromInt(ctx.metrics.space(.sm));
        var heights: [lines]f32 = undefined;
        const window = gallery.row_layouts.visible(.{
            .first = scroll_window.first,
            .count = count,
            .height = lines * model.line,
            .width = @max(0, ctx.metrics.size.width - 2 * padding),
        }, &heights, &model.rows) catch |err| switch (err) {
            // Each row takes at least one of four lines and the cache has eight slots.
            error.CacheFull, error.WindowFull => unreachable,
            // An invalid viewport cannot show rows.
            error.InvalidWidth, error.InvalidHeight => return,
        };
        for (window.first..window.end, heights[0 .. window.end - window.first]) |index, height| {
            _ = try component.column_begin(ctx, @src(), .{
                .key = .{ .number = index },
                .width = .grow,
                .height = .{ .fixed = height },
            });
            if (try view.begin(ctx, @src(), model.generation(@intCast(index)))) {
                defer view.end(ctx);
                var bytes: [32]u8 = undefined;
                const title = std.mem.print(&bytes, "Retained row {d}", .{index + 1}) catch
                    unreachable;
                _ = try element.label(ctx, @src(), title, .{ .wrap = .none });
                if (model.detail(@intCast(index))) {
                    _ = try element.label(ctx, @src(), "Row detail", .{
                        .color = .muted,
                        .wrap = .none,
                    });
                }
            }
            component.column_end(ctx);
        }
    }

    fn layers(gallery: *Gallery, ctx: *Context) Error!void {
        if (gallery.toast) {
            const pixel = ctx.metrics.unit == .pixel;
            _ = try layer.Overlay.new()
                .layer(.toast)
                .occlusion(.except_scroll)
                .placement(.bottom_right)
                .card(if (pixel) .{ .padding = .xl } else .{
                    .tag = "toast",
                    .gap = .sm,
                    .padding = .xs,
                    .fill = .raised,
                    .border = .thin,
                    .radius = .round,
                    .align_y = .center,
                })
                .begin(ctx, @src());
            if (!pixel) _ = try element.label(ctx, @src(), "Saved", .{ .wrap = .none });
            var saved: SavedToast = .{};
            try elements.mount(ctx, SavedToast, &saved, SavedToast.render);
            if (saved.closed) {
                gallery.toast = false;
                gallery.act(.toast_close);
                ctx.refresh(@src());
            }
            layer.Overlay.end(ctx);
        }
        if (gallery.modal_open) {
            const pixel = ctx.metrics.unit == .pixel;
            const scale = ctx.metrics.line / 20;
            _ = try layer.Overlay.new()
                .layer(.modal)
                .placement(.center)
                .backdrop()
                .card(.{
                    .tag = "modal",
                    .direction = .column,
                    .gap = .sm,
                    .width = if (pixel) .{ .fixed = @min(
                        520 * scale,
                        @max(0, ctx.metrics.size.width - 48 * scale),
                    ) } else .fit,
                    .padding = if (pixel) .compact_height else .md,
                    .fill = .surface,
                    .border = .thin,
                    .radius = .card,
                })
                .begin(ctx, @src());
            _ = try element.label(ctx, @src(), "Discard the changes?", .{ .wrap = .none });
            _ = try component.row_begin(ctx, @src(), .{ .gap = .sm });
            if (try Button.wide(ctx, @src(), "OK", .{ .tag = "modal_ok" })) {
                gallery.modal_open = false;
                gallery.act(.modal_ok);
            }
            if (try Button.wide(ctx, @src(), "Cancel", .{
                .tag = "modal_cancel",
                .variant = .subtle,
            })) {
                gallery.modal_open = false;
                gallery.act(.modal_cancel);
            }
            component.row_end(ctx);
            layer.Overlay.end(ctx);
        }
    }
};

/// The Saved notice: the card and its message in pixels, the close button alone in cells.
const SavedToast = struct {
    closed: bool = false,

    fn render(
        saved: *SavedToast,
        window: *elements.Window,
        cx: *elements.Cx(SavedToast),
    ) elements.Element {
        _ = saved;
        const ctx = window.context();
        const close = toast_card.close(ctx, "toast_close").on_click(cx.listener(on_close));
        if (ctx.metrics.unit == .cell) return close;
        return toast_card.new(ctx, .border_focus).child(toast_card.message("Saved")).child(close);
    }

    fn on_close(saved: *SavedToast, _: *elements.Cx(SavedToast)) void {
        saved.closed = true;
    }
};

const RowModel = struct {
    rows: measured_list.Model = .{ .key = key, .measure = measure },
    view_id: @import("ymui").id.Id,
    line: f32,
    compact: bool,

    fn detail(model: RowModel, row: u32) bool {
        return !model.compact and row % 2 == 1;
    }

    fn generation(model: RowModel, row: u32) u64 {
        const line_bits: u32 = @bitCast(model.line);
        return (@as(u64, line_bits) << 1) | @intFromBool(model.detail(row));
    }

    fn key(rows: *measured_list.Model, row: u32) measured_list.RowKey {
        const model: *RowModel = @fieldParentPtr("rows", rows);
        return .{ .view_id = model.view_id, .row_id = row, .generation = model.generation(row) };
    }

    fn measure(rows: *measured_list.Model, row: u32, _: f32) f32 {
        const model: *RowModel = @fieldParentPtr("rows", rows);
        return if (model.detail(row)) 2 * model.line else model.line;
    }
};

fn gallery_row(ctx: *const Context, points: f32) element.BoxOptions {
    const pixel = ctx.metrics.unit == .pixel;
    return .{
        .width = .grow,
        .height = if (pixel) .{ .fixed = points * ctx.metrics.line / 20 } else .fit,
        .gap = if (pixel) .row_gap else .sm,
        .align_y = .center,
    };
}

/// A width of `columns` text columns: cells in a terminal, the advance of the ui text in pixels.
fn width_of(ctx: *const Context, columns: u16) f32 {
    const one = ctx.text_size(.ui, "m").width;
    return one * @as(f32, @floatFromInt(columns));
}
