//! An exclusive Settings screen. Navigation selects locations; only an explicit field action
//! can enter the existing schema editor or produce a settings write.
const std = @import("std");
const ymui = @import("ymui");
const index = @import("settings_index.zig");
const palette_file = @import("palette.zig");
const Status = @import("status.zig").Status;
const Palette = palette_file.Palette;
const Action = palette_file.Action;
const Error = ymui.context.Error || std.mem.Allocator.Error;
const Context = ymui.Context;
const Page = index.Page;
const Catalog = index.Catalog;
const Location = index.Location;
const Source = std.lang.SourceLocation;

const Sizes = struct {
    header: f32,
    row: f32,
    rail: f32,
    narrow: bool,

    fn of(ctx: *const Context) Sizes {
        const m = &ctx.metrics;
        const inset: f32 = @floatFromInt(m.space(.sm));
        const row = m.line + 2 * inset;
        return .{
            .header = row + 2 * inset,
            .row = row,
            .narrow = !m.side_panel_fits(),
            .rail = if (m.side_panel_fits()) m.side_panel_width else row + inset,
        };
    }

    fn rows(s: Sizes, ctx: *const Context, reserve: f32, height: f32) u16 {
        const extent = @max(0, ctx.metrics.size.height - s.header - reserve);
        return @intFromFloat(@min(65535, @max(1, @floor(extent / height))));
    }
};

pub const Window = struct {
    shown: bool = false,
    /// About reads local credits and has no page in the editable schema.
    schema_page: ?Page = .general,
    anchor: ?u32 = null,
    reveal: bool = false,
    revision: ?u32 = null,
    bytes: [palette_file.FILTER_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    cursor: u32 = 0,

    pub fn shortcut(key: ymui.event.Key) bool {
        const command: ymui.event.Modifiers = if (@import("builtin").os.tag == .macos)
            .{ .super = true }
        else
            .{ .ctrl = true };
        return key.action == .press and key.code == .codepoint and
            key.codepoint == ',' and key.mods.eql(command);
    }

    pub fn open(window: *Window) void {
        window.* = .{ .shown = true };
    }

    /// Opens Settings at `page` (the command palette's "Settings: PAGE" rows).
    pub fn open_page(window: *Window, page: Page) void {
        window.* = .{ .shown = true, .schema_page = page };
    }

    fn close(window: *Window, ctx: *Context, palette: *Palette) void {
        window.shown = false;
        palette.close();
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    fn pick(window: *Window, ctx: *Context, catalog: *const Catalog, at: ?u32) void {
        window.schema_page = if (at) |i| catalog.page_of(catalog.items[i]) else null;
        window.anchor = at;
        window.reveal = true;
        window.len = 0;
        window.cursor = 0;
        ctx.focus = .none;
        ctx.refresh(@src());
    }

    /// The app calls this instead of building the workspace. Its normal write intent handler
    /// consumes the returned action. The shell never copies a value into the host schema.
    pub fn draw(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        status: *const Status,
    ) Error!?Action {
        std.debug.assert(window.shown);
        const catalog = &palette.catalog;
        if (window.revision != palette.schema_revision) {
            window.revision = palette.schema_revision;
            window.anchor = null;
            window.cursor = 0;
            var exists = window.schema_page == null;
            for (catalog.items[0..catalog.count]) |item| {
                if (item == .page and item.page == window.schema_page) exists = true;
            }
            if (!exists and catalog.count > 0) window.schema_page = catalog.items[0].page;
        }
        // A schema refresh can remove the open field and take the old list back to its root.
        if (palette.shown and palette.level == .settings) palette.close();
        const editing = palette.shown;
        const sizes = Sizes.of(ctx);
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "settings_window",
            .width = .grow,
            .height = .grow,
            .fill = .background,
            .clip_x = true,
            .clip_y = true,
        });
        defer ymui.column_end(ctx);
        ctx.tab_group_begin(0, true);
        defer ctx.tab_group_end();
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "settings_header",
            .width = .grow,
            .height = .{ .fixed = sizes.header },
            .gap = .md,
            .padding_x = .sm,
            .align_y = .center,
            .fill = .raised,
        });
        _ = try ymui.label(ctx, @src(), "Settings", .{ .role = .bold, .wrap = .none });
        if (!editing) {
            try window.search_field(ctx, palette, sizes);
        } else try ymui.spacer(ctx, @src(), .none);
        const closed = try ymui.button(ctx, @src(), "Close", .{
            .tag = "settings_close",
            .tab_index = 1,
        });
        ymui.row_end(ctx);
        if (closed) window.close(ctx, palette);
        if (!window.shown) return null;
        if (editing) {
            const keyed = palette.take_keys(ctx, status);
            if (palette.shown) {
                const rows = sizes.rows(ctx, 3 * ctx.metrics.line, ctx.metrics.line);
                return palette.draw_list(ctx, status, true, @min(rows, palette_file.ROWS_SHOWN));
            }
            ctx.refresh(@src());
            return keyed;
        }
        _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
        defer ymui.row_end(ctx);
        const searching = window.len > 0;
        var clipped: ?u32 = null;
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "settings_nav",
            .width = .{ .fixed = sizes.rail },
            .height = .grow,
            .fill = .surface,
            .clip_x = true,
            .clip_y = true,
        });
        if (searching and !sizes.narrow) {
            clipped = try window.results(ctx, palette, sizes, sizes.rail);
        } else try window.pages(ctx, catalog, sizes);
        ymui.column_end(ctx);
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "settings_content",
            .width = .grow,
            .height = .grow,
            .clip_x = true,
            .clip_y = true,
        });
        defer ymui.column_end(ctx);
        // A clipped hit discloses its full label in the reading area, without another popup.
        if (clipped) |at| try disclosure(ctx, palette, at);
        if (searching and sizes.narrow) {
            const width = ctx.metrics.size.width - sizes.rail;
            if (try window.results(ctx, palette, sizes, width)) |at| {
                try disclosure(ctx, palette, at);
            }
            return null;
        }
        return window.content(ctx, palette, status, sizes, clipped != null);
    }

    fn search_field(window: *Window, ctx: *Context, palette: *Palette, sizes: Sizes) Error!void {
        const id = try ctx.make_id(@src(), .none);
        _ = try ymui.element.interact(ctx, @src(), id, .{ .tab = .field });
        for (ctx.frame_events()) |*event| {
            if (event.handled or !window.shown) continue;
            switch (event.data) {
                .key => |key| {
                    if (shortcut(key)) {
                        window.close(ctx, palette);
                        ctx.handle(event, @src());
                        continue;
                    }
                    if (key.mods.ctrl or key.mods.super or key.mods.alt) continue;
                    const focused = ctx.focus == id;
                    switch (key.code) {
                        .escape => if (focused and window.len > 0) {
                            window.len = 0;
                            window.cursor = 0;
                        } else if (focused) {
                            ctx.focus = .none;
                        } else window.close(ctx, palette),
                        .codepoint => if (!focused and key.codepoint == '/') {
                            ctx.focus_from_keyboard(id, @src());
                        } else if (focused) {
                            window.append(ctx.event_text(key.text));
                        } else continue,
                        .backspace => if (focused) {
                            if (window.len > 0) {
                                window.len -= 1;
                                while (window.len > 0 and window.bytes[window.len] & 0xc0 == 0x80)
                                    window.len -= 1;
                            }
                            window.cursor = 0;
                        } else continue,
                        .up, .down, .enter => if (focused) {
                            if (window.len > 0) window.result_key(ctx, palette, key.code);
                        } else continue,
                        else => continue,
                    }
                },
                .paste => |paste| if (ctx.focus == id) {
                    const raw = ctx.event_text(paste.text);
                    window.append(raw[0 .. std.mem.findAny(u8, raw, "\r\n") orelse raw.len]);
                } else continue,
                else => continue,
            }
            ctx.handle(event, @src());
            ctx.refresh(@src());
        }
        const focused = ctx.focus == id;
        try ymui.element.box_open(ctx, id, .{
            .tag = "settings_search",
            .semantic = .text_field,
            .width = .grow,
            .height = .{ .fixed = sizes.row },
            .align_y = .center,
            .padding_x = .sm,
            .fill = .surface,
            .border = .thin,
            .border_color = if (focused) .focus else .border,
            .clip_x = true,
            .radius = .inner,
        });
        defer ymui.box_end(ctx);
        const query = window.bytes[0..window.len];
        const label = if (query.len > 0) query else if (focused) "Search settings" else "Search  /";
        _ = try ymui.label(ctx, @src(), label, .{
            .color = if (query.len == 0) .muted else .strong,
            .wrap = .none,
        });
        if (focused) {
            const inset: f32 = @floatFromInt(ctx.metrics.space(.sm));
            const width = if (ctx.box_of(id)) |box| box.width else sizes.rail;
            ctx.set_caret(id, .{ .box = .{
                .x = @max(inset, @min(width - inset, inset + ctx.text_size(.ui, query).width)),
                .y = (sizes.row - ctx.metrics.line) / 2,
                .width = @floatFromInt(ctx.metrics.border(.thin)),
                .height = ctx.metrics.line,
            } });
        }
    }

    fn append(window: *Window, bytes: []const u8) void {
        const kept = @import("markdown.zig").clip_utf8(bytes, window.bytes.len - window.len);
        @memcpy(window.bytes[window.len..][0..kept.len], kept);
        window.len += @intCast(kept.len);
        window.cursor = 0;
    }

    fn result_key(
        window: *Window,
        ctx: *Context,
        palette: *const Palette,
        key: ymui.event.KeyCode,
    ) void {
        var buffer: [index.COUNT_MAX]u32 = undefined;
        const hits = palette.catalog.search(&palette.schema, window.bytes[0..window.len], &buffer);
        if (hits.len == 0) return;
        const last: u32 = @intCast(hits.len - 1);
        window.cursor = @min(last, window.cursor);
        switch (key) {
            .up => window.cursor -|= 1,
            .down => window.cursor = @min(last, window.cursor + 1),
            .enter => window.pick(ctx, &palette.catalog, hits[window.cursor]),
            else => unreachable,
        }
    }

    fn pages(window: *Window, ctx: *Context, catalog: *const Catalog, sizes: Sizes) Error!void {
        const NavLine = union(enum) { group: index.Group, page: ?u32 };
        const capacity = std.enums.values(Page).len + std.enums.values(index.Group).len + 1;
        var storage: [capacity]NavLine = undefined;
        var lines: std.ArrayList(NavLine) = .initBuffer(&storage);
        var previous: ?index.Group = null;
        var selected: u32 = 0;
        for (catalog.items[0..catalog.count], 0..) |item, at| {
            if (item != .page) continue;
            const page = item.page;
            if (!sizes.narrow and previous != page.group() and page.group() != .preferences) {
                lines.appendAssumeCapacity(.{ .group = page.group() });
            }
            previous = page.group();
            if (page == window.schema_page) selected = @intCast(lines.items.len);
            lines.appendAssumeCapacity(.{ .page = @intCast(at) });
        }
        if (window.schema_page == null) selected = @intCast(lines.items.len);
        lines.appendAssumeCapacity(.{ .page = null });
        const list = try ymui.scroll.scroll_list_begin(ctx, @src(), @intCast(lines.items.len), .{
            .rows = sizes.rows(ctx, 0, sizes.row),
            .row_height = sizes.row,
            .reveal = selected,
        });
        defer ymui.scroll.scroll_list_end(ctx);
        for (lines.items[list.first..list.end]) |line| {
            if (line == .group) {
                _ = try ymui.row_begin(ctx, @src(), .{
                    .key = .{ .number = @backingInt(line.group) },
                    .width = .grow,
                    .height = .{ .fixed = sizes.row },
                    .align_y = .center,
                    .padding_x = .sm,
                });
                if (line.group.heading()) |heading| _ = try ymui.label(ctx, @src(), heading, .{
                    .role = .small,
                    .color = .muted,
                });
                ymui.row_end(ctx);
                continue;
            }
            const page: ?Page = if (line.page) |at| catalog.items[at].page else null;
            const button = try control(
                ctx,
                @src(),
                line.page orelse index.COUNT_MAX,
                if (page) |p| @tagName(p) else "about",
                sizes.row,
                window.schema_page == page,
            );
            const icon: ymui.command.Icon = if (page) |p| p.icon() else .file;
            _ = try ymui.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .wrap = .none });
            if (!sizes.narrow) {
                const title = if (page) |p| p.title() else "About";
                _ = try ymui.label(ctx, @src(), title, .{ .wrap = .none });
            }
            ymui.row_end(ctx);
            if (button.fired()) window.pick(ctx, catalog, line.page);
        }
    }

    fn results(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        sizes: Sizes,
        width: f32,
    ) Error!?u32 {
        var buffer: [index.COUNT_MAX]u32 = undefined;
        const catalog = &palette.catalog;
        const hits = catalog.search(&palette.schema, window.bytes[0..window.len], &buffer);
        if (hits.len == 0) {
            _ = try ymui.label(ctx, @src(), "No settings found", .{ .tag = "settings_no_hits" });
            return null;
        }
        const row_height = sizes.row + ctx.metrics.line;
        const rows = sizes.rows(ctx, if (sizes.narrow) row_height else 0, row_height);
        const list = try ymui.scroll.scroll_list_begin(ctx, @src(), @intCast(hits.len), .{
            .tag = "settings_hits",
            .rows = rows,
            .row_height = row_height,
            .reveal = window.cursor,
        });
        defer ymui.scroll.scroll_list_end(ctx);
        var clipped: ?u32 = null;
        const inset: f32 = @floatFromInt(ctx.metrics.space(.sm));
        for (hits[list.first..list.end], list.first..) |at, ordinal| {
            const selected = window.cursor == ordinal;
            const item = catalog.items[at];
            const title = catalog.title(&palette.schema, item);
            const id = try ctx.make_id(@src(), .{ .number = at });
            const hit = try ymui.element.interact(ctx, @src(), id, .{ .tab_index = 2 });
            try ymui.element.box_open(ctx, id, .{
                .direction = .column,
                .width = .grow,
                .height = .{ .fixed = row_height },
                .tag = if (selected) "settings_hit_selected" else "settings_hit",
                .semantic = .list_item,
                .clip_x = true,
                .padding_x = .sm,
                .align_y = .center,
                .fill = look(hit, selected),
            });
            _ = try ymui.label(ctx, @src(), title, .{ .wrap = .none });
            _ = try ymui.label(ctx, @src(), catalog.page_of(item).title(), .{
                .role = .small,
                .color = .muted,
                .wrap = .none,
            });
            ymui.box_end(ctx);
            if (hit.hovered and ctx.text_size(.ui, title).width > width - inset * 2) clipped = at;
            if (hit.fired()) window.pick(ctx, catalog, at);
        }
        return clipped;
    }

    fn content(
        window: *Window,
        ctx: *Context,
        palette: *Palette,
        status: *const Status,
        sizes: Sizes,
        tip: bool,
    ) Error!?Action {
        const reserve = sizes.row + (if (tip) sizes.row * 2 else 0);
        const page = window.schema_page orelse {
            const rows = sizes.rows(ctx, reserve, sizes.row);
            try @import("settings_about.zig").draw(ctx, sizes.row, rows, window.reveal);
            window.reveal = false;
            return null;
        };
        const catalog = &palette.catalog;
        if (catalog.count == 0) {
            _ = try ymui.label(ctx, @src(), "No editable settings", .{});
            return null;
        }
        var first: u32 = 0;
        while (first < catalog.count and catalog.page_of(catalog.items[first]) != page)
            first += 1;
        std.debug.assert(first < catalog.count);
        var end = first + 1;
        while (end < catalog.count and catalog.page_of(catalog.items[end]) == page) end += 1;
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .height = .{ .fixed = sizes.row },
            .align_y = .center,
            .padding_x = .sm,
        });
        _ = try ymui.label(ctx, @src(), page.title(), .{
            .tag = "settings_page",
            .role = .bold,
        });
        ymui.row_end(ctx);
        const start = first + 1;
        const target = window.anchor orelse first;
        const list = try ymui.scroll.scroll_list_begin(ctx, @src(), end - start, .{
            .key = .{ .number = @backingInt(page) },
            .tag = "settings_rows",
            .rows = sizes.rows(ctx, reserve, sizes.row),
            .row_height = sizes.row,
            .reveal = target -| start,
            .force_reveal = window.reveal,
        });
        defer ymui.scroll.scroll_list_end(ctx);
        window.reveal = false;
        var chosen: ?Action = null;
        for (start + list.first..start + list.end) |ordinal| {
            const at: u32 = @intCast(ordinal);
            const item = catalog.items[at];
            const title = catalog.title(&palette.schema, item);
            const anchored = window.anchor == at;
            if (item == .section) {
                _ = try ymui.row_begin(ctx, @src(), .{
                    .key = .{ .number = at },
                    .width = .grow,
                    .height = .{ .fixed = sizes.row },
                    .fill = if (anchored) .selection else .surface,
                    .align_y = .center,
                    .padding_x = .sm,
                    .tag = if (anchored) "settings_anchor" else "settings_section",
                });
                _ = try ymui.label(ctx, @src(), title, .{ .role = .small, .color = .accent });
                ymui.row_end(ctx);
                continue;
            }
            const row = item.row;
            const key = palette.schema.entries[row].key();
            const hit = try control(ctx, @src(), at, key, sizes.row, anchored);
            _ = try ymui.label(ctx, @src(), title, .{
                .tag = if (anchored) "settings_anchor" else "",
                .wrap = .none,
            });
            try ymui.spacer(ctx, @src(), .none);
            _ = try ymui.label(ctx, @src(), palette.value_text(row, status), .{
                .color = .muted,
                .wrap = .none,
            });
            ymui.row_end(ctx);
            if (hit.fired() and chosen == null and !palette.shown) {
                window.anchor = at;
                chosen = palette.edit_field(row, status);
                ctx.focus = .none;
                ctx.refresh(@src());
            }
        }
        return chosen;
    }
};

fn look(hit: ymui.element.Interaction, selected: bool) ymui.command.ColorToken {
    if (hit.focused and hit.ring) return .hover;
    if (selected) return .selection;
    return if (hit.hovered) .hover else .none;
}

fn control(
    ctx: *Context,
    src: Source,
    key: u32,
    tag: []const u8,
    height: f32,
    selected: bool,
) Error!ymui.element.Interaction {
    const id = try ctx.make_id(src, .{ .number = key });
    const hit = try ymui.element.interact(ctx, src, id, .{ .tab_index = 2 });
    try ymui.element.box_open(ctx, id, .{
        .tag = tag,
        .semantic = .button,
        .width = .grow,
        .height = .{ .fixed = height },
        .align_y = .center,
        .gap = .sm,
        .padding_x = .sm,
        .clip_x = true,
        .fill = look(hit, selected),
    });
    return hit;
}

fn disclosure(ctx: *Context, palette: *const Palette, at: u32) Error!void {
    const item = palette.catalog.items[at];
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "settings_hit_detail",
        .width = .grow,
        .fill = .raised,
        .padding_x = .sm,
    });
    _ = try ymui.label(ctx, @src(), palette.catalog.title(&palette.schema, item), .{});
    _ = try ymui.label(ctx, @src(), palette.catalog.page_of(item).title(), .{ .color = .accent });
    ymui.column_end(ctx);
}
