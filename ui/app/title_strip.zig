//! The title strip over the cards: the breadcrumb in its middle (project, session, owner, and the
//! session's menu button `⋯` while a session is open) and, at its right edge, the pill of the
//! two side toggles. The growing places on the two sides of the breadcrumb take the same
//! width, so the breadcrumb stays in the middle of the strip.

const std = @import("std");
const ymui = @import("ymui");
const view_key = @import("view_key.zig");
const frame_layout = @import("frame_layout.zig");

const crumb_menu = @import("crumb_menu.zig");
const Tabs = @import("worker_tabs.zig").Tabs;
const Context = ymui.Context;
const Sizes = frame_layout.Sizes;
const Panels = frame_layout.Panels;
const Side = frame_layout.Side;
const ColorToken = ymui.command.ColorToken;
const Icon = ymui.command.Icon;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const Error = frame_layout.Error;

/// The texts of the breadcrumb.
pub const Crumbs = struct {
    /// The project folder's name; empty: no project part.
    project: []const u8,
    /// The open session's title, else "New session".
    session: []const u8,
    /// A session is open: its menu button shows.
    session_open: bool,
    session_menu_open: bool = false,
    can_pick: bool,
    can_pick_project: bool = false,
    main_note: []const u8,
    parent: ?crumb_menu.ParentInfo = null,
    project_entries: []const crumb_menu.ProjectEntry = &.{},
};

/// The empty parts of the strip that drag the window. A replayed row keeps the IDs of its last
/// build here.
pub const Drag = struct {
    pad: ymui.Id = .none,
    left: ymui.Id = .none,
    middle: ymui.Id = .none,
};

pub const Action = union(enum) {
    none,
    toggle: Side,
    select: crumb_menu.Choice,
    session_menu: ymui.Id,
};

pub fn draw(
    ctx: *Context,
    sizes: Sizes,
    crumbs: Crumbs,
    panels: *const Panels,
    workers: *const Tabs,
    menu: *crumb_menu.Menu,
    drag: *Drag,
) Error!Action {
    assert(sizes.title > 0);
    var action: Action = .none;
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "title",
        .fill = if (ctx.metrics.unit == .pixel) .title_bar else .none,
        .width = .grow,
        .height = .{ .fixed = sizes.title },
        .align_y = .center,
    });
    const active = workers.active;
    const worker_label = if (active) |tab| workers.session_id(workers.index_at(tab)) else "Main";
    const key = view_key.hash(.{ .title = .{
        .project = crumbs.project,
        .session = crumbs.session,
        .open = crumbs.session_open,
        .can_pick = crumbs.can_pick,
        .left = panels.shown(.left),
        .right = panels.shown(.right),
        .workers = workers.count != 0,
        .worker = worker_label,
        .worker_active = active != null,
        .menu_kind = @backingInt(menu.kind),
        .session_menu_open = crumbs.session_menu_open,
        .inset = ctx.title_inset,
    } });
    // A replayed row keeps the crumb IDs of its last build in `menu`.
    if (try ymui.view.begin(ctx, @src(), key)) {
        defer ymui.view.end(ctx);
        // The window buttons float over the left of the strip (src/gui/app_header.odin:902).
        drag.pad = try ymui.element.box_begin(ctx, @src(), .{
            .width = .{ .fixed = @max(sizes.title_pad_left, ctx.title_inset) },
            .height = .grow,
        });
        ymui.box_end(ctx);
        drag.left = try grow(ctx, @src());
        var project_id: ymui.Id = .none;
        if (crumbs.project.len > 0) {
            const proj_open = menu.kind == .project and menu.anchor != .none and
                menu.anchor == menu.project;
            const proj = try crumb_part(
                ctx,
                @src(),
                sizes,
                crumbs.project,
                .project,
                .muted,
                crumbs.can_pick_project,
                proj_open,
            );
            project_id = proj.id;
            if (proj.fired() and crumbs.can_pick_project) menu.toggle_project(ctx, project_id);
            try separator(ctx, @src(), sizes);
        }
        const root_color: ColorToken = if (active != null) .muted else .strong;
        const sess_open = menu.kind == .workers and menu.anchor != .none and
            menu.anchor == menu.session;
        const session = try crumb_part(
            ctx,
            @src(),
            sizes,
            crumbs.session,
            .session,
            root_color,
            crumbs.can_pick,
            sess_open,
        );
        if (session.fired() and crumbs.can_pick) menu.toggle(ctx, session.id, workers);
        var worker_id: ymui.Id = .none;
        if (workers.count != 0) {
            try separator(ctx, @src(), sizes);
            const color: ColorToken = if (active != null) .strong else .muted;
            const pick = crumbs.can_pick;
            const work_open = menu.kind == .workers and menu.anchor != .none and
                menu.anchor == menu.worker;
            const worker = try crumb_part(
                ctx,
                @src(),
                sizes,
                worker_label,
                .worker,
                color,
                pick,
                work_open,
            );
            worker_id = worker.id;
            if (worker.fired() and pick) menu.toggle(ctx, worker_id, workers);
        }
        menu.project = if (crumbs.can_pick_project) project_id else .none;
        menu.session = if (crumbs.can_pick) session.id else .none;
        menu.worker = worker_id;
        if (crumbs.session_open) {
            try space(ctx, @src(), sizes.gap);
            const menu_btn = try icon_box_id(
                ctx,
                @src(),
                .more,
                sizes.chip,
                crumbs.session_menu_open,
                "session_menu",
                "Session actions",
            );
            if (menu_btn.fired) action = .{ .session_menu = menu_btn.id };
        }
        _ = try ymui.row_begin(ctx, @src(), .{
            .width = .grow,
            .height = .grow,
            .align_y = .center,
        });
        drag.middle = try grow(ctx, @src());
        _ = try ymui.row_begin(ctx, @src(), .{
            .tag = "panel_pair",
            .height = .{ .fixed = sizes.chip },
            .padding = .xs,
            .gap = .xs,
            .fill = .surface,
            .radius = if (ctx.metrics.unit == .pixel) .group else .round,
            .align_y = .center,
        });
        const left_shown = panels.shown(.left);
        if (try icon_box(ctx, @src(), .panel_left, sizes.toggle, left_shown, "toggle_side")) {
            action = .{ .toggle = .left };
        }
        const right_shown = panels.shown(.right);
        if (try icon_box(ctx, @src(), .panel_right, sizes.toggle, right_shown, "toggle_diff")) {
            action = .{ .toggle = .right };
        }
        ymui.row_end(ctx);
        ymui.row_end(ctx);
        try space(ctx, @src(), sizes.title_pad_right);
    }
    ymui.row_end(ctx);
    // The empty parts drag the window (src/gui/app_header.odin:939-941).
    if (ctx.metrics.unit == .pixel) {
        ctx.window_drag(drag.pad);
        ctx.window_drag(drag.left);
        ctx.window_drag(drag.middle);
    }
    if (menu.anchor != .none) {
        const valid = menu.anchor == menu.session or menu.anchor == menu.worker or
            menu.anchor == menu.project;
        if (!valid) {
            menu.* = .{};
        } else if (try menu.draw(
            ctx,
            sizes,
            workers,
            crumbs.session,
            crumbs.main_note,
            crumbs.parent,
            crumbs.project_entries,
        )) |choice| {
            action = .{ .select = choice };
        }
    }
    return action;
}

/// An empty box that takes the space left in the row; its ID for the drag rectangles.
fn grow(ctx: *Context, src: SourceLocation) Error!ymui.Id {
    const id = try ymui.element.box_begin(ctx, src, .{ .width = .grow, .height = .grow });
    ymui.box_end(ctx);
    return id;
}

/// An empty place `width` wide; none for a width of 0.
fn space(ctx: *Context, src: SourceLocation, width: f32) Error!void {
    if (width <= 0) return;
    _ = try ymui.box_begin(ctx, src, .{ .width = .{ .fixed = width } });
    ymui.box_end(ctx);
}

/// A part of the breadcrumb: its text, cut at `crumb_max`; the hover fill says it is a button.
fn crumb_part(
    ctx: *Context,
    src: SourceLocation,
    sizes: Sizes,
    text: []const u8,
    part: enum { project, session, worker },
    color: ColorToken,
    selectable: bool,
    open: bool,
) Error!ymui.element.Interaction {
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{
        .tab = if (selectable) .stop else null,
        // Shift+Tab from a pane without widget focus must not land on its inactive prompt.
        .tab_index = 1,
    });
    const width = @min(ctx.text_size(.ui, text).width + sizes.crumb_extra, sizes.crumb_max);
    const lit = hit.hovered or hit.ring or open;
    try ymui.element.box_open(ctx, id, .{
        .tag = switch (part) {
            .project => "crumb_project",
            .session => "crumb_session",
            .worker => "crumb_worker",
        },
        .semantic = .button,
        .width = .{ .fixed = width },
        .height = .{ .fixed = sizes.chip },
        .padding_x = .sm,
        .fill = if (lit) .hover else .none,
        .radius = .round,
        .align_y = .center,
        .clip_x = true,
    });
    const text_color: ColorToken = if (hit.hovered or open) .strong else color;
    var fit_buf: [256]u8 = undefined;
    const shown = @import("sidebar.zig").fit_text(
        ctx,
        .ui,
        text,
        @max(0, width - sizes.crumb_extra),
        &fit_buf,
    );
    _ = try ymui.label(ctx, src, shown, .{
        .tag = if (part == .worker) "crumb_owner" else "",
        .color = text_color,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    return hit;
}

/// The › between two parts, with clear space on its two sides.
fn separator(ctx: *Context, src: SourceLocation, sizes: Sizes) Error!void {
    _ = try ymui.box_begin(ctx, src, .{
        .width = .{ .fixed = sizes.crumb_separator },
        .height = .{ .fixed = sizes.chip },
        .align_x = .center,
        .align_y = .center,
    });
    const icon: Icon = .chevron_right;
    _ = try ymui.label(ctx, @src(), icon.glyph(), .{
        .role = .small,
        .color = .faint,
        .icon = icon,
        .wrap = .none,
    });
    ymui.box_end(ctx);
}

const IconHit = struct { id: ymui.Id, fired: bool };

fn icon_box_id(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    size: f32,
    on: bool,
    tag: []const u8,
    tip: []const u8,
) Error!IconHit {
    assert(icon != .none);
    const id = try ctx.make_id(src, .none);
    const hit = try ymui.element.interact(ctx, src, id, .{ .tab = null });
    var resolved = ymui.element.resolve(ctx, .icon, .none, hit.states(on, false));
    if (ctx.metrics.unit == .pixel and icon != .more) resolved.radius = .inner;
    try ymui.element.styled_open(ctx, id, resolved, .{
        .tag = tag,
        .semantic = .toggle,
        .width = .{ .fixed = size },
        .height = .{ .fixed = size },
        .align_x = .center,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, src, icon.glyph(), .{
        .color = resolved.text(),
        .icon = icon,
        .wrap = .none,
    });
    ymui.box_end(ctx);
    if (hit.hovered and tip.len > 0) try ymui.Tooltip.new(id).text(tip).side(.below).show(ctx);
    return .{ .id = id, .fired = hit.fired() };
}

/// A square button `size` wide with an icon in its middle, lit while `on`. True on a click.
fn icon_box(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    size: f32,
    on: bool,
    tag: []const u8,
) Error!bool {
    return (try icon_box_id(ctx, src, icon, size, on, tag, "")).fired;
}
