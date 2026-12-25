//! The title strip over the cards: the breadcrumb in its middle (project, session, owner, and the
//! session's menu button `⋯` while a session is open) and, at its right edge, the pill of the
//! two side toggles. The growing places on the two sides of the breadcrumb take the same
//! width, so the breadcrumb stays in the middle of the strip.

const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const view_key = @import("../../state/view_key.zig");
const frame_layout = @import("frame_layout.zig");

const crumb_menu = @import("crumb_menu.zig");
const App = @import("../../app.zig").App;
const subagent_activity = @import("../../pages/chat/subagents/subagent_activity.zig");
const Context = titan.Context;
const Sizes = frame_layout.Sizes;
const Panels = frame_layout.Panels;
const Side = frame_layout.Side;
const ColorToken = titan.command.ColorToken;
const Icon = titan.command.Icon;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const Error = frame_layout.Error;

/// The texts of the breadcrumb.
pub const Crumbs = struct {
    /// The project folder's name; empty: no project part.
    project: []const u8,
    /// Disambiguating path tail (e.g. "projects/ymir") when another project shares the basename.
    project_place: []const u8 = "",
    /// Full project root path shown in the project crumb tooltip and dropdown header.
    project_root: []const u8 = "",
    /// Active git branch or worktree label for the current project, when known.
    project_branch: []const u8 = "",
    /// The open session's title, else "New session".
    session: []const u8,
    /// A session is open: its menu button shows.
    session_open: bool,
    session_menu_open: bool = false,
    can_pick: bool,
    can_pick_project: bool = false,
    main_note: []const u8,
    btw_active: bool = false,
    parent: ?crumb_menu.ParentInfo = null,
    project_entries: []const crumb_menu.ProjectEntry = &.{},
};

/// The empty parts of the strip that drag the window. A replayed row keeps the IDs of its last
/// build here.
pub const Drag = struct {
    pad: titan.Id = .none,
    left: titan.Id = .none,
    middle: titan.Id = .none,
    project: titan.Id = .none,
};

pub const Action = union(enum) {
    none,
    toggle: Side,
    select: crumb_menu.Choice,
    session_menu: titan.Id,
    open_find,
    open_workflows,
    toggle_btw,
    nav_back,
    nav_forward,
    open_launcher: titan.Id,
};

pub fn draw(
    ctx: *Context,
    sizes: Sizes,
    crumbs: Crumbs,
    panels: *const Panels,
    app: *const App,
    menu: *crumb_menu.Menu,
    drag: *Drag,
) Error!Action {
    assert(sizes.title > 0);
    var action: Action = .none;
    const pixels = ctx.metrics.unit == .pixel;
    var title_tree = elements.open(ctx);
    var title_el = div().at(@src()).tag("title").w(.grow)
        .h(.{ .fixed = sizes.title }).items_center()
        .bg(if (pixels) .background else .none);
    if (pixels) {
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        title_el = title_el.border(.thin).border_color(.border_variant)
            .border_override(tokens.border_soft).overlay_border()
            .border_sides(.{ .bottom = true, .top = false, .left = false, .right = false });
    }
    const title = try title_tree.begin_and_close(ctx, title_el);
    const subagents = &app.subagents;
    const active = subagents.active;
    var name_buffer: [subagent_activity.DISPLAY_TITLE_BUF_MAX]u8 = undefined;
    const show_owner_crumb = subagents.count != 0 or crumbs.btw_active;
    const owner_active = active != null or crumbs.btw_active;
    const subagent_label = if (active) |tab|
        app.subagent_tab_display_title(tab, &name_buffer)
    else if (crumbs.btw_active)
        "/btw"
    else
        "Main";
    const key = view_key.hash(.{ .title = .{
        .project = crumbs.project,
        .project_place = crumbs.project_place,
        .project_root = crumbs.project_root,
        .project_branch = crumbs.project_branch,
        .session = crumbs.session,
        .open = crumbs.session_open,
        .can_pick = crumbs.can_pick,
        .left = panels.shown(.left),
        .right = panels.shown(.right),
        .subagents = subagents.count != 0,
        .subagent = subagent_label,
        .subagent_active = active != null,
        .btw_active = crumbs.btw_active,
        .menu_kind = @backingInt(menu.kind),
        .session_menu_open = crumbs.session_menu_open,
        .inset = ctx.title_inset,
        .find_open = app.view.find.shown,
        .workflows_open = app.workflows.open,
        .wide_actions = pixels and ctx.metrics.size.width >= sizes.crumb_branch_min_width * 1.4,
        .can_back = app.nav_history.can_back(),
        .can_forward = app.nav_history.can_forward(),
    } });
    // A replayed row keeps the crumb IDs of its last build in `menu`.
    if (try titan.view.begin(ctx, @src(), key)) {
        defer titan.view.end(ctx);
        const wide_actions = pixels and
            ctx.metrics.size.width >= sizes.crumb_branch_min_width * 1.4;
        const nav_visible = pixels and
            ctx.metrics.size.width >= sizes.crumb_branch_min_width;
        // The window buttons float over the left of the strip when sidebar is closed.
        {
            var tree = elements.open(ctx);
            defer tree.close();
            const need_inset = ctx.title_inset > 0 and (!pixels or !panels.drawn(.left));
            const pad_w = if (need_inset)
                @max(sizes.title_pad_left, ctx.title_inset)
            else if (pixels and ctx.metrics.size.width >= sizes.crumb_branch_min_width)
                sizes.title_pad_left
            else if (!pixels)
                sizes.title_pad_left
            else
                0;
            drag.pad = try tree.lower_id(ctx, div().at(@src())
                .w(.{ .fixed = pad_w }).h(.grow));
        }
        if (pixels) {
            // Workbench v2 main-hdr: left-aligned sidebar toggle, nav buttons, and breadcrumbs.
            const left_shown = panels.shown(.left);
            const left_tip = if (left_shown) "Hide left panel (⌘B)" else "Show left panel (⌘B)";
            const left_hit = try icon_box(
                ctx,
                @src(),
                .panel_left,
                sizes.toggle,
                left_shown,
                "toggle_side",
                left_tip,
            );
            if (left_hit.fired) action = .{ .toggle = .left };
            if (nav_visible) {
                const back_hit = try icon_box(
                    ctx,
                    @src(),
                    .chevron_left,
                    sizes.toggle,
                    false,
                    "hdr_nav_back",
                    if (app.nav_history.can_back()) "Back (⌘[)" else "No previous page",
                );
                if (back_hit.fired and app.nav_history.can_back()) action = .nav_back;
                const fwd_hit = try icon_box(
                    ctx,
                    @src(),
                    .chevron_right,
                    sizes.toggle,
                    false,
                    "hdr_nav_fwd",
                    if (app.nav_history.can_forward()) "Forward (⌘])" else "No next page",
                );
                if (fwd_hit.fired and app.nav_history.can_forward()) action = .nav_forward;
            }
            try kit.Gap.put_w(ctx, @src(), @floatFromInt(ctx.metrics.space(.xs)));
            drag.left = .none;
        } else {
            drag.left = try grow(ctx, @src());
        }
        var project_id: titan.Id = .none;
        if (crumbs.project.len > 0) {
            const proj_open = menu.kind == .project and menu.anchor != .none and
                menu.anchor == menu.project;
            const proj_text = if (crumbs.project_place.len > 0)
                crumbs.project_place
            else
                crumbs.project;
            const proj_branch = if (ctx.metrics.size.width >= sizes.crumb_branch_min_width)
                crumbs.project_branch
            else
                "";
            const proj = try crumb_part(
                ctx,
                @src(),
                sizes,
                proj_text,
                proj_branch,
                .project,
                .muted,
                crumbs.can_pick_project,
                proj_open,
            );
            project_id = proj.id;
            if (proj.fired() and crumbs.can_pick_project) menu.toggle_project(ctx, project_id);
            try separator(ctx, @src(), sizes, "crumb_sep_project");
        }
        drag.project = project_id;
        const root_color: ColorToken = if (owner_active) .muted else .strong;
        const sess_open = menu.kind == .subagents and menu.anchor != .none and
            menu.anchor == menu.session;
        const session = try crumb_part(
            ctx,
            @src(),
            sizes,
            crumbs.session,
            "",
            .session,
            root_color,
            crumbs.can_pick,
            sess_open,
        );
        if (session.fired() and crumbs.can_pick) menu.toggle(ctx, session.id, subagents);
        var subagent_id: titan.Id = .none;
        if (show_owner_crumb) {
            try separator(ctx, @src(), sizes, "crumb_sep_session");
            const color: ColorToken = if (owner_active) .strong else .muted;
            const pick = crumbs.can_pick;
            const work_open = menu.kind == .subagents and menu.anchor != .none and
                menu.anchor == menu.subagent;
            const subagent = try crumb_part(
                ctx,
                @src(),
                sizes,
                subagent_label,
                "",
                .subagent,
                color,
                pick,
                work_open,
            );
            subagent_id = subagent.id;
            if (subagent.fired() and pick) menu.toggle(ctx, subagent_id, subagents);
        }
        menu.project = if (crumbs.can_pick_project) project_id else .none;
        menu.session = if (crumbs.can_pick) session.id else .none;
        menu.subagent = subagent_id;
        if (crumbs.session_open) {
            try kit.Gap.put_w(ctx, @src(), sizes.gap);
            const menu_btn = try icon_box(
                ctx,
                @src(),
                .more,
                sizes.toggle,
                crumbs.session_menu_open,
                "session_menu",
                "Session actions",
            );
            if (menu_btn.fired) action = .{ .session_menu = menu_btn.id };
        }
        const right = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).size_full()
            .items_center());
        drag.middle = try grow(ctx, @src());
        if (pixels and app.current() != null and
            app.subagent_tab_count() == 0 and !crumbs.btw_active)
        {
            const plus_hit = try icon_box(
                ctx,
                @src(),
                .plus,
                sizes.toggle,
                app.diff.launcher == .center,
                "center_plus",
                "Open view (Diff, Git, Files, Terminal)",
            );
            if (plus_hit.fired) action = .{ .open_launcher = plus_hit.id };
            try kit.Gap.put_w(ctx, @src(), @floatFromInt(ctx.metrics.space(.xs)));
        }
        if (wide_actions) {
            if (crumbs.session_open) {
                const find_hit = try icon_box(
                    ctx,
                    @src(),
                    .search,
                    sizes.toggle,
                    app.view.find.shown,
                    "hdr_find",
                    "Find in conversation (⌘F)",
                );
                if (find_hit.fired) action = .open_find;
                try kit.Gap.put_w(ctx, @src(), sizes.gap);
                const btw_id = try ctx.make_id(@src(), .none);
                const btw_hit = try titan.element.interact(ctx, @src(), btw_id, .{ .tab = null });
                const btw_fill: ColorToken = if (crumbs.btw_active)
                    .selection
                else if (btw_hit.hovered)
                    .hover
                else
                    .none;
                const btw_color: ColorToken = if (crumbs.btw_active)
                    .accent
                else if (btw_hit.hovered)
                    .strong
                else
                    .muted;
                var btw_tree = elements.open(ctx);
                defer btw_tree.close();
                try btw_tree.lower(
                    ctx,
                    div().with_id(btw_id).tag("hdr_btw").semantic(.button)
                        .h(.{ .fixed = sizes.toggle }).px(.sm).rounded(.round)
                        .items_center().bg(btw_fill)
                        .child(elements.text("btw").text_role(.small).text_color(btw_color)
                        .whitespace_nowrap()),
                );
                try titan.Tooltip.new(btw_id).text("Side chat /btw (⌘/)").side(.below).show(ctx);
                if (btw_hit.fired()) action = .toggle_btw;
                try kit.Gap.put_w(ctx, @src(), sizes.gap);
            }
            const wf_hit = try icon_box(
                ctx,
                @src(),
                .layers_2,
                sizes.toggle,
                app.workflows.open,
                "hdr_workflows",
                "Workflows (.zon Builder & Catalog)",
            );
            if (wf_hit.fired) action = .open_workflows;
            try kit.Gap.put_w(ctx, @src(), @floatFromInt(ctx.metrics.space(.sm)));
        }
        if (pixels) {
            if (!panels.absent.get(.right)) {
                const pair = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                    .tag("panel_pair").h(.{ .fixed = sizes.chip }).items_center());
                const right_shown = panels.shown(.right);
                const right_tip = if (right_shown)
                    "Hide right panel (⌘J)"
                else
                    "Show right panel (⌘J)";
                const right_hit = try icon_box(
                    ctx,
                    @src(),
                    .panel_right,
                    sizes.toggle,
                    right_shown,
                    "toggle_diff",
                    right_tip,
                );
                if (right_hit.fired) action = .{ .toggle = .right };
                pair.end(ctx);
            }
        } else {
            const pair = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
                .tag("panel_pair").h(.{ .fixed = sizes.chip }).p(.xs).gap(.xs)
                .items_center().bg(.surface).rounded(.round));
            const left_shown = panels.shown(.left);
            const left_tip = if (left_shown) "Hide left panel" else "Show left panel";
            const left_hit = try icon_box(
                ctx,
                @src(),
                .panel_left,
                sizes.toggle,
                left_shown,
                "toggle_side",
                left_tip,
            );
            if (left_hit.fired) action = .{ .toggle = .left };
            if (!panels.absent.get(.right)) {
                const right_shown = panels.shown(.right);
                const right_tip = if (right_shown) "Hide right panel" else "Show right panel";
                const right_hit = try icon_box(
                    ctx,
                    @src(),
                    .panel_right,
                    sizes.toggle,
                    right_shown,
                    "toggle_diff",
                    right_tip,
                );
                if (right_hit.fired) action = .{ .toggle = .right };
            }
            pair.end(ctx);
        }
        right.end(ctx);
        try kit.Gap.put_w(ctx, @src(), if (pixels) sizes.title_pad_left else sizes.title_pad_right);
    }
    title.end(ctx);
    // The empty parts drag the window (src/gui/app_header.odin:939-941).
    if (ctx.metrics.unit == .pixel) {
        ctx.window_drag(drag.pad);
        ctx.window_drag(drag.left);
        ctx.window_drag(drag.middle);
    }
    if (crumbs.project_root.len > 0 and drag.project != .none and
        !(menu.kind == .project and menu.anchor == drag.project))
    {
        try titan.Tooltip.new(drag.project).text(crumbs.project_root).side(.below).show(ctx);
    }
    if (menu.anchor != .none) {
        const valid = menu.anchor == menu.session or menu.anchor == menu.subagent or
            menu.anchor == menu.project;
        if (!valid) {
            menu.* = .{};
        } else if (try menu.draw(
            ctx,
            sizes,
            app,
            crumbs.session,
            crumbs.main_note,
            crumbs.btw_active,
            crumbs.parent,
            crumbs.project_entries,
            .{ .root = crumbs.project_root, .branch = crumbs.project_branch },
        )) |choice| {
            action = .{ .select = choice };
        }
    }
    return action;
}

/// An empty box that takes the space left in the row; its ID for the drag rectangles.
fn grow(ctx: *Context, src: SourceLocation) Error!titan.Id {
    var tree = elements.open(ctx);
    defer tree.close();
    return tree.lower_id(ctx, div().with_id(try ctx.make_id(src, .none)).size_full());
}

/// A part of the breadcrumb: its text, cut at `crumb_max`; the hover fill says it is a button.
fn crumb_part(
    ctx: *Context,
    src: SourceLocation,
    sizes: Sizes,
    text: []const u8,
    secondary: []const u8,
    part: enum { project, session, subagent },
    color: ColorToken,
    selectable: bool,
    open: bool,
) Error!titan.element.Interaction {
    const sidebar = @import("../sidebar/sidebar.zig");
    const id = try ctx.make_id(src, .none);
    const hit = try titan.element.interact(ctx, src, id, .{
        .tab = if (selectable) .stop else null,
        // Shift+Tab from a pane without widget focus must not land on its inactive prompt.
        .tab_index = 1,
    });
    const pad_x: f32 = @floatFromInt(ctx.metrics.space(.sm) * 2);
    const max_inner = @max(@as(f32, 0), sizes.crumb_max - pad_x);
    var fit_buf: [256]u8 = undefined;
    const shown = sidebar.fit_text(ctx, .ui, text, max_inner, &fit_buf);
    const primary_w = ctx.text_size(.ui, shown).width;
    var sec_buf: [128]u8 = undefined;
    var shown_sec: []const u8 = "";
    var inner_w = primary_w;
    if (secondary.len > 0) {
        const gap = ctx.metrics.gap(.sm);
        const avail = max_inner - primary_w - gap;
        if (avail >= sizes.crumb_secondary_min) {
            const fitted = sidebar.fit_text(ctx, .small, secondary, avail, &sec_buf);
            if (fitted.len > 0) {
                shown_sec = fitted;
                inner_w = primary_w + gap + ctx.text_size(.small, shown_sec).width;
            }
        }
    }
    const width = inner_w + pad_x;
    const lit = hit.hovered or hit.ring or open;
    const tag = switch (part) {
        .project => "crumb_project",
        .session => "crumb_session",
        .subagent => "crumb_subagent",
    };
    const box = try elements.open(ctx).begin_and_close(ctx, div().with_id(id).tag(tag)
        .semantic(.button).w(.{ .fixed = width }).h(.{ .fixed = sizes.chip }).px(.sm)
        .gap(if (shown_sec.len > 0) .sm else .none).items_center()
        .bg(if (lit) .hover else .none).rounded(.round).overflow_x_hidden());
    const text_color: ColorToken = if (hit.hovered or open) .strong else color;
    _ = try titan.label(ctx, src, shown, .{
        .tag = if (part == .subagent) "crumb_owner" else "",
        .color = text_color,
        .wrap = .none,
    });
    if (shown_sec.len > 0) {
        _ = try titan.label(ctx, @src(), shown_sec, .{
            .tag = "crumb_project_branch",
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
    }
    box.end(ctx);
    return hit;
}

/// The › between two parts, in a compact box with contrast-safe `.muted` ink.
fn separator(ctx: *Context, src: SourceLocation, sizes: Sizes, tag: []const u8) Error!void {
    const box = try elements.open(ctx).begin_and_close(ctx, div()
        .with_id(try ctx.make_id(src, .none)).tag(tag).w(.{ .fixed = sizes.crumb_separator })
        .h(.{ .fixed = sizes.chip }).justify_center().items_center());
    const icon: Icon = .chevron_right;
    _ = try titan.label(ctx, @src(), icon.glyph(), .{
        .role = .small,
        .color = .muted,
        .icon = icon,
        .icon_size = .small,
        .wrap = .none,
    });
    box.end(ctx);
}

const IconHit = struct { id: titan.Id, fired: bool };

/// A square button `size` wide with an icon in its middle, lit while `on`; `tip` names it.
fn icon_box(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    size: f32,
    on: bool,
    tag: []const u8,
    tip: []const u8,
) Error!IconHit {
    const id = try ctx.make_id(src, .none);
    const hit = try kit.IconButton.draw(ctx, id, icon, .{
        .tag = tag,
        .shape = .fixed,
        .side = size,
        .semantic = .toggle,
        .radius = if (ctx.metrics.unit == .pixel and icon != .more) .inner else null,
        .icon_size = .normal,
        .tooltip_text = tip,
        .tab_index = 1,
        .on = on,
    });
    return .{ .id = id, .fired = hit.fired() };
}
