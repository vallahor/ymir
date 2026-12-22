//! Breadcrumb dropdown menus: project sessions (Open, Recent, New session) and session
//! owners (Main, subagents, and optional fork parent lineage).
const std = @import("std");
const titan = @import("titan");
const wire = @import("ymir_client").wire;
const Tabs = @import("../../pages/chat/subagents/subagent_tabs.zig").Tabs;
const App = @import("../../app.zig").App;
const subagent_activity = @import("../../pages/chat/subagents/subagent_activity.zig");
const Sizes = @import("frame_layout.zig").Sizes;
const elements = titan.elements;
const div = elements.div;
const ChoiceRow = titan.components.ChoiceRow;
const Context = titan.Context;
const Id = titan.Id;
const Error = titan.context.Error;

const ROWS_VISIBLE_MAX = 8;
pub const PROJECT_MENU_ROWS: u32 = 8;
pub const PROJECT_ENTRIES_MAX: u32 = 24;
const SUBAGENT_TAG_PREFIX = "crumb_pick_";
const TAG_BYTES_MAX = SUBAGENT_TAG_PREFIX.len + @import("ymir_client").client.SESSION_ID_BYTES_MAX;

pub const Kind = enum(u8) { none, subagents, project };

pub const Choice = union(enum) {
    main,
    subagent: u32,
    session: u32,
    new_session,
};

pub const ProjectEntry = struct {
    session_index: u32,
    title: []const u8,
    note: []const u8,
    open: bool,
    current: bool,
    status: wire.SessionStatus,
};

pub const ParentInfo = struct {
    session_index: u32,
    title: []const u8,
};

pub const ProjectInfo = struct {
    root: []const u8 = "",
    branch: []const u8 = "",
};

/// Places a menu above or below its anchor within the viewport (`app_header.odin:385`).
pub fn menu_place(
    anchor: titan.metrics.Rect,
    width: f32,
    height: f32,
    viewport: titan.metrics.Size,
    scale: f32,
) titan.metrics.Rect {
    const gap = 4 * scale;
    const edge = 8 * scale;
    const below = @max(0, viewport.height - (anchor.y + anchor.height + gap) - edge);
    const above = @max(0, anchor.y - gap - edge);
    var rect: titan.metrics.Rect = .{ .x = 0, .y = 0, .width = width, .height = height };
    if (height <= below or below >= above) {
        rect.height = @min(height, below);
        rect.y = anchor.y + anchor.height + gap;
    } else {
        rect.height = @min(height, above);
        rect.y = anchor.y - gap - rect.height;
    }
    const raw_x = if (anchor.x + anchor.width / 2 < viewport.width / 2)
        anchor.x
    else
        anchor.x + anchor.width - width;
    const max_x = @max(edge, viewport.width - width - edge);
    rect.x = std.math.clamp(raw_x, edge, max_x);
    return rect;
}

/// Maps a keyboard item slot `item` to its visual row in the subagents menu (skipping the
/// empty-roster notice line when no subagents exist and a parent row is shown).
pub fn subagent_item_row(item: u32, subagent_count: u32) u32 {
    return if (subagent_count > 0 or item == 0) item else item + 1;
}

pub const Menu = struct {
    kind: Kind = .none,
    anchor: Id = .none,
    project: Id = .none,
    session: Id = .none,
    subagent: Id = .none,
    card: Id = .none,
    cursor: u32 = 0,

    pub fn close(menu: *Menu) void {
        menu.* = .{};
    }

    pub fn toggle(menu: *Menu, ctx: *Context, id: Id, subagents: *const Tabs) void {
        menu.* = if (menu.anchor == id) .{} else .{
            .kind = .subagents,
            .anchor = id,
            .cursor = if (subagents.active) |tab| subagents.index_at(tab) + 1 else 0,
        };
        ctx.refresh(@src());
    }

    pub fn toggle_project(menu: *Menu, ctx: *Context, id: Id) void {
        menu.* = if (menu.anchor == id and menu.kind == .project) .{} else .{
            .kind = .project,
            .anchor = id,
            .cursor = 0,
        };
        ctx.refresh(@src());
    }

    fn pick_subagent(
        menu: *Menu,
        ctx: *Context,
        row: u32,
        subagent_count: u32,
        parent: ?ParentInfo,
    ) ?Choice {
        menu.* = .{};
        ctx.refresh(@src());
        if (row == 0) return .main;
        if (row <= subagent_count) return .{ .subagent = row - 1 };
        if (parent) |p| return .{ .session = p.session_index };
        return null;
    }

    fn pick_project(
        menu: *Menu,
        ctx: *Context,
        row: u32,
        entries: []const ProjectEntry,
    ) Choice {
        menu.* = .{};
        ctx.refresh(@src());
        if (row < entries.len) return .{ .session = entries[row].session_index };
        return .new_session;
    }

    /// The open menu takes its input before the pane underneath it.
    pub fn input(
        menu: *Menu,
        ctx: *Context,
        subagent_count: u32,
        btw_active: bool,
        parent: ?ParentInfo,
        project_entries: []const ProjectEntry,
    ) ?Choice {
        if (menu.anchor == .none) return null;
        const max_cursor: u32 = switch (menu.kind) {
            .none => return null,
            .subagents => subagent_count + @as(u32, if (parent != null) 1 else 0),
            .project => @intCast(project_entries.len),
        };
        menu.cursor = @min(menu.cursor, max_cursor);
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            switch (event.data) {
                .key => |key| {
                    if (key.mods.ctrl or key.mods.alt or key.mods.super) continue;
                    if (key.mods.shift and key.code != .tab) continue;
                    switch (key.code) {
                        .up, .down, .tab, .home, .end, .enter, .escape => {},
                        else => continue,
                    }
                    ctx.handle(event, @src());
                    if (key.action != .press and key.code != .up and key.code != .down) continue;
                    switch (key.code) {
                        .up => menu.cursor -|= 1,
                        .down => menu.cursor = @min(max_cursor, menu.cursor + 1),
                        .tab => menu.cursor = if (key.mods.shift)
                            menu.cursor -| 1
                        else
                            @min(max_cursor, menu.cursor + 1),
                        .home => menu.cursor = 0,
                        .end => menu.cursor = max_cursor,
                        .enter => switch (menu.kind) {
                            .none => {},
                            .subagents => {
                                if (subagent_count != 0 or btw_active or
                                    (parent != null and menu.cursor > 0))
                                {
                                    return menu.pick_subagent(
                                        ctx,
                                        menu.cursor,
                                        subagent_count,
                                        parent,
                                    );
                                }
                            },
                            .project => return menu.pick_project(ctx, menu.cursor, project_entries),
                        },
                        .escape => menu.* = .{},
                        else => unreachable,
                    }
                },
                .wheel => |wheel| {
                    if (!inside(ctx, menu.card, wheel.position)) continue;
                    ctx.handle(event, @src());
                    if (wheel.delta.y > 0) menu.cursor = @min(max_cursor, menu.cursor + 1);
                    if (wheel.delta.y < 0) menu.cursor -|= 1;
                },
                .mouse => |mouse| {
                    if (mouse.action != .press) continue;
                    if (inside(ctx, menu.anchor, mouse.position)) continue;
                    if (inside(ctx, menu.card, mouse.position)) continue;
                    ctx.handle(event, @src());
                    menu.* = .{};
                },
                .paste, .compose => ctx.handle(event, @src()),
                .focus_lost => menu.* = .{},
                else => continue,
            }
            ctx.refresh(@src());
            if (menu.anchor == .none) break;
        }
        return null;
    }

    pub fn draw(
        menu: *Menu,
        ctx: *Context,
        sizes: Sizes,
        app: *const App,
        session: []const u8,
        main_note: []const u8,
        btw_active: bool,
        parent: ?ParentInfo,
        project_entries: []const ProjectEntry,
        project_info: ProjectInfo,
    ) Error!?Choice {
        return switch (menu.kind) {
            .none => null,
            .subagents => menu.draw_subagents(
                ctx,
                sizes,
                app,
                session,
                main_note,
                btw_active,
                parent,
            ),
            .project => menu.draw_project(ctx, sizes, project_entries, project_info),
        };
    }

    /// Only build a window of rows. A session id keys each clickable subagent across resyncs.
    fn draw_subagents(
        menu: *Menu,
        ctx: *Context,
        sizes: Sizes,
        app: *const App,
        session: []const u8,
        main_note: []const u8,
        btw_active: bool,
        parent: ?ParentInfo,
    ) Error!?Choice {
        const subagents = &app.subagents;
        const anchor = ctx.box_of(menu.anchor) orelse return null;
        const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / 20 else 1;
        const width = @min(ctx.metrics.size.width, sizes.crumb_max);
        const padding = ctx.metrics.gap(.menu_hover_inset);
        const row_gap = ctx.metrics.gap(.menu_row_gap);
        const has_parent = parent != null;
        const total_items: u32 = @as(u32, subagents.count) + 1 + @as(u32, if (has_parent) 1 else 0);
        const empty_rows: u32 = if (subagents.count == 0)
            (if (subagents.loading) 1 else 2)
        else
            0;
        const est_rows: u32 = @min(ROWS_VISIBLE_MAX, total_items + empty_rows);
        const est_gaps: f32 = @floatFromInt(est_rows -| 1);
        const est_h = @as(f32, @floatFromInt(est_rows)) * sizes.chip +
            est_gaps * row_gap + 2 * padding;
        const placed = menu_place(anchor, width, est_h, ctx.metrics.size, scale);
        menu.card = try titan.Overlay.new()
            .origin(.{ .x = placed.x, .y = placed.y })
            .trap(true)
            .card(.{
                .tag = "crumb_choices",
                .direction = .column,
                .width = .{ .fixed = width },
                .padding = .menu_hover_inset,
                .gap = .menu_row_gap,
                .fill = .surface,
                .border = .thin,
                .radius = .round,
            })
            .begin(ctx, @src());
        defer titan.Overlay.end(ctx);
        const count: u32 = @as(u32, subagents.count) + 1;
        menu.cursor = @min(menu.cursor, total_items - 1);
        const available = @max(0, placed.height - 2 * padding);
        const fit = @max(1, @floor((available + row_gap) / (sizes.chip + row_gap)));
        const visible: u32 = @intFromFloat(@min(ROWS_VISIBLE_MAX, fit));
        const subagent_cursor = @min(menu.cursor, count - 1);
        const first = subagent_cursor -| (visible - 1);
        const active: ?u32 = if (subagents.active) |tab|
            subagents.index_at(tab) + 1
        else if (btw_active)
            null
        else
            0;
        for (first..@min(count, first + visible)) |i| {
            const row: u32 = @intCast(i);
            const main = row == 0;
            var name_buffer: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
            const name = if (main)
                "Main"
            else
                app.subagent_display_title(row - 1, &name_buffer);
            const session_id = if (main) "" else subagents.session_id(row - 1);
            const key: titan.id.Key = if (main) .none else .{ .text = session_id };
            const id = try ctx.make_id(@src(), key);
            const hit = try titan.element.interact(ctx, @src(), id, .{
                .tab = null,
                .disabled = subagents.count == 0 and !btw_active,
            });
            // Row tags use the same durable identity as the interaction, not the list offset.
            var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
            const tag = if (main) "crumb_main" else std.mem.print(
                &tag_bytes,
                SUBAGENT_TAG_PREFIX ++ "{s}",
                .{session_id},
            ) catch unreachable; // Sized for the prefix and the longest accepted id.
            const note = if (main) main_note else @tagName(subagents.states[row - 1]);
            {
                var tree = elements.open(ctx);
                defer tree.close();
                var line = ChoiceRow.new(.{
                    .height = sizes.chip,
                    .hot = hit.hovered,
                    .keyed = row == menu.cursor,
                }).with_id(id).tag(tag);
                if (active != null and row == active.?) line = line.child(check_icon());
                line = line.child(elements.text(name).whitespace_nowrap());
                if (main) line = line.child(elements.text(session).whitespace_nowrap());
                try tree.lower(ctx, line.child(elements.text(note).text_color(.muted)
                    .whitespace_nowrap()));
            }
            if (hit.fired()) return menu.pick_subagent(ctx, row, subagents.count, parent);
        }
        if (subagents.count == 0) {
            if (subagents.loading) {
                const loading = try elements.open(ctx).begin_and_close(
                    ctx,
                    div().at(@src()).tag("crumb_loading").w(.grow).p(.sm).gap(.sm).items_center(),
                );
                defer loading.end(ctx);
                try titan.components.Spinner.draw(ctx, @src(), .{
                    .tag = "crumb_loading_spinner",
                    .size = .compact,
                });
                _ = try titan.label(ctx, @src(), "Loading subagents…", .{
                    .role = .small,
                    .color = .muted,
                });
            } else {
                _ = try titan.components.EmptyState.new("No subagents")
                    .variant(.compact)
                    .tag("crumb_empty")
                    .description("Start a subagent from chat to see it here.")
                    .show(ctx, @src());
            }
        }
        if (parent) |p| {
            try titan.components.Rule.put_h(ctx, @src(), titan.components.Rule.hairline(ctx));
            const p_row = count;
            const pid = try ctx.make_id(@src(), .none);
            const phit = try titan.element.interact(ctx, @src(), pid, .{ .tab = null });
            var fbuf: [160]u8 = undefined;
            const label = std.mem.print(&fbuf, "forked from {s}", .{p.title}) catch "forked from";
            {
                var tree = elements.open(ctx);
                defer tree.close();
                try tree.lower(ctx, ChoiceRow.new(.{
                    .height = sizes.chip,
                    .hot = phit.hovered,
                    .keyed = p_row == menu.cursor,
                }).with_id(pid).tag("crumb_parent").child(elements.text(label).text_color(.muted)
                    .whitespace_nowrap()));
            }
            if (phit.hovered) {
                try titan.Tooltip.new(pid)
                    .text("Open the session this one was forked from")
                    .side(.above)
                    .show(ctx);
            }
            if (phit.fired()) return menu.pick_subagent(ctx, p_row, subagents.count, parent);
        }
        return null;
    }

    fn draw_project(
        menu: *Menu,
        ctx: *Context,
        sizes: Sizes,
        entries: []const ProjectEntry,
        project_info: ProjectInfo,
    ) Error!?Choice {
        const anchor = ctx.box_of(menu.anchor) orelse return null;
        const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / 20 else 1;
        const width = @min(
            ctx.metrics.size.width - 16 * scale,
            if (ctx.metrics.unit == .pixel) 360 * scale else 42,
        );
        const padding = ctx.metrics.gap(.menu_hover_inset);
        const row_gap = ctx.metrics.gap(.menu_row_gap);
        var open_n: usize = 0;
        for (entries) |entry| if (entry.open) {
            open_n += 1;
        };
        const heads: usize = @as(usize, if (open_n > 0) 1 else 0) +
            @as(usize, if (entries.len > open_n) 1 else 0);
        const has_header = project_info.root.len > 0 or project_info.branch.len > 0;
        const header_rows: usize = @as(usize, if (project_info.root.len > 0) 1 else 0) +
            @as(usize, if (project_info.branch.len > 0) 1 else 0);
        const total_rows = entries.len + 1 + heads + header_rows;
        const est_gaps: f32 = @floatFromInt(total_rows -| 1);
        const est_h = @as(f32, @floatFromInt(total_rows)) * sizes.chip +
            est_gaps * row_gap + 2 * padding;
        const placed = menu_place(anchor, width, est_h, ctx.metrics.size, scale);
        menu.card = try titan.Overlay.new()
            .origin(.{ .x = placed.x, .y = placed.y })
            .trap(true)
            .card(.{
                .tag = "crumb_project_choices",
                .direction = .column,
                .width = .{ .fixed = width },
                .padding = .menu_hover_inset,
                .gap = .menu_row_gap,
                .fill = .surface,
                .border = .thin,
                .radius = .round,
            })
            .begin(ctx, @src());
        defer titan.Overlay.end(ctx);

        if (has_header) {
            try draw_project_header(ctx, width - 2 * padding, project_info);
            try titan.components.Rule.put_h(ctx, @src(), titan.components.Rule.hairline(ctx));
        }

        menu.cursor = @min(menu.cursor, @as(u32, @intCast(entries.len)));
        for (entries, 0..) |entry, i| {
            const row: u32 = @intCast(i);
            if (i == 0 and open_n > 0) {
                try draw_menu_head(ctx, sizes, "Open", "crumb_head_open");
            } else if (i == open_n) {
                try draw_menu_head(ctx, sizes, "Recent", "crumb_head_recent");
            }
            const id = try ctx.make_id(@src(), .{ .number = i });
            const hit = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
            var tag_buf: [32]u8 = undefined;
            const tag = std.mem.print(&tag_buf, "crumb_project_row_{d}", .{i}) catch
                "crumb_project_row";
            var tree = elements.open(ctx);
            defer tree.close();
            var line = ChoiceRow.new(.{
                .height = sizes.chip,
                .hot = hit.hovered,
                .keyed = row == menu.cursor,
            }).with_id(id).tag(tag);
            if (entry.current) line = line.child(check_icon().text_color(.accent));
            const title = if (entry.title.len > 0) entry.title else "(empty)";
            line = line.child(elements.text(title)
                .text_color(if (entry.current) .strong else .text).whitespace_nowrap())
                .child(div().w(.grow).h(.grow));
            if (entry.note.len > 0) {
                line = line.child(elements.text(entry.note).text_role(.small)
                    .text_color(.faint_text).whitespace_nowrap());
            }
            try tree.lower(ctx, line);
            if (hit.fired()) return menu.pick_project(ctx, row, entries);
        }

        try titan.components.Rule.put_h(ctx, @src(), titan.components.Rule.hairline(ctx));
        const new_row: u32 = @intCast(entries.len);
        const nid = try ctx.make_id(@src(), .none);
        const nhit = try titan.element.interact(ctx, @src(), nid, .{ .tab = null });
        var tree = elements.open(ctx);
        defer tree.close();
        try tree.lower(ctx, ChoiceRow.new(.{
            .height = sizes.chip,
            .hot = nhit.hovered,
            .keyed = new_row == menu.cursor,
        }).with_id(nid).tag("crumb_project_new")
            .child(elements.text("+").text_color(.muted).whitespace_nowrap())
            .child(elements.text("New session").whitespace_nowrap()));
        if (nhit.fired()) return menu.pick_project(ctx, new_row, entries);
        return null;
    }
};

fn draw_project_header(
    ctx: *Context,
    inner_width: f32,
    info: ProjectInfo,
) Error!void {
    const sidebar = @import("../sidebar/sidebar.zig");
    const pad_x: f32 = @floatFromInt(ctx.metrics.space(.sm) * 2);
    const max_w = @max(@as(f32, 0), inner_width - pad_x);
    var tree = elements.open(ctx);
    defer tree.close();
    var col = div().id("crumb_project_header").tag("crumb_project_header")
        .flex_col().w(.grow).px(.sm).py(.xs).gap(.xs).overflow_x_hidden();
    var root_buf: [256]u8 = undefined;
    if (info.root.len > 0) {
        const shown_root = sidebar.fit_text(ctx, .small, info.root, max_w, &root_buf);
        col = col.child(div().tag("crumb_project_path").w(.grow).overflow_x_hidden()
            .child(elements.text(shown_root).text_role(.small).text_color(.text)
            .whitespace_nowrap()));
    }
    var branch_buf: [128]u8 = undefined;
    if (info.branch.len > 0) {
        const icon: titan.command.Icon = .git_branch;
        const icon_w = icon.side(&ctx.metrics) + ctx.metrics.gap(.xs);
        const shown_branch = sidebar.fit_text(
            ctx,
            .small,
            info.branch,
            @max(@as(f32, 0), max_w - icon_w),
            &branch_buf,
        );
        col = col.child(div().tag("crumb_project_branch_info").flex_row().w(.grow)
            .items_center().gap(.xs).overflow_x_hidden()
            .child(elements.text(icon.glyph()).icon(icon).text_role(.small).text_color(.muted))
            .child(elements.text(shown_branch).text_role(.small).text_color(.muted)
            .whitespace_nowrap()));
    }
    try tree.lower(ctx, col);
}

fn draw_menu_head(ctx: *Context, sizes: Sizes, label: []const u8, tag: []const u8) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().id(tag).tag(tag).w(.grow).h(.{ .fixed = sizes.chip }).px(.sm)
        .items_center().child(elements.text(label).text_role(.small).text_color(.faint_text)
        .whitespace_nowrap()));
}

fn check_icon() elements.Element {
    const icon: titan.command.Icon = .check;
    return elements.text(icon.glyph()).icon(icon);
}

fn inside(ctx: *Context, id: Id, point: titan.metrics.Point) bool {
    const rect = ctx.box_of(id) orelse return false;
    return rect.contains(point);
}
