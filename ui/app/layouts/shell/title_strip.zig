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

/// Always-expand defaults for Codemode cards controlled from the shell header popover.
pub const CmExpandDefaults = struct {
    codemode: bool = false,
    ran: bool = false,
    output: bool = false,

    pub fn all_on(self: CmExpandDefaults) bool {
        return self.codemode and self.ran and self.output;
    }

    pub fn any_on(self: CmExpandDefaults) bool {
        return self.codemode or self.ran or self.output;
    }

    pub fn set_all(self: *CmExpandDefaults, on: bool) void {
        self.codemode = on;
        self.ran = on;
        self.output = on;
    }
};

/// State for the shell header Codemode expand-defaults quick popover.
pub const CmExpandState = struct {
    open: bool = false,
    defaults: CmExpandDefaults = .{},
    anchor_id: titan.Id = .none,
    overlay_id: titan.Id = .none,
};

/// The empty parts of the strip that drag the window, plus shell header popover state.
/// A replayed row keeps the IDs of its last build here.
pub const Drag = struct {
    pad: titan.Id = .none,
    left: titan.Id = .none,
    middle: titan.Id = .none,
    project: titan.Id = .none,
    cm_expand: CmExpandState = .{},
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
    const active_proj_info = active_project_profile(app);
    const strip_w = if (pixels)
        frame_layout.widths(sizes, panels, ctx.metrics.size.width).center
    else
        ctx.metrics.size.width;
    const strip_w_q: u32 = @intFromFloat(@max(@as(f32, 0), @round(strip_w)));
    const wide_actions = pixels and strip_w >= ctx.metrics.px(520, 0);
    const nav_visible = pixels and strip_w >= ctx.metrics.px(460, 0);
    const show_proj_branch = if (pixels)
        strip_w >= ctx.metrics.px(380, 0)
    else
        strip_w >= sizes.crumb_branch_min_width;
    const need_inset = ctx.title_inset > 0 and (!pixels or !panels.drawn(.left));
    const pad_w = if (need_inset)
        @max(sizes.title_pad_left, ctx.title_inset)
    else if (!pixels or strip_w >= ctx.metrics.px(380, 0))
        sizes.title_pad_left
    else
        0;
    const show_center_plus = pixels and app.current() != null and
        app.subagent_tab_count() == 0 and !crumbs.btw_active;
    const xs_gap: f32 = @floatFromInt(ctx.metrics.space(.xs));
    const sm_gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const tpad_x: f32 = @floatFromInt(ctx.metrics.space(.toolbar_pad) * 2);
    const icon_sm = ctx.metrics.px(14, 1);
    const prof_label = if (active_proj_info.name.len > 0)
        active_proj_info.name
    else
        "Isolated";
    const has_profile = pixels and (active_proj_info.strict or active_proj_info.name.len > 0);
    const prof_w: f32 = if (has_profile)
        sm_gap + tpad_x + (if (active_proj_info.strict) icon_sm + ctx.metrics.gap(.xs) else 0) +
            ctx.text_size(.small, prof_label).width
    else
        0;
    var reserved: f32 = 0;
    if (pixels) {
        const btw_w = tpad_x + icon_sm + ctx.metrics.gap(.xs) + ctx.text_size(.small, "btw").width;
        const left_chrome = pad_w + sizes.toggle + xs_gap +
            (if (nav_visible) sizes.toggle * 2 else 0);
        const wide_chrome = if (wide_actions)
            (sizes.toggle + xs_gap) +
                (if (crumbs.session_open) sizes.toggle + sizes.gap + btw_w + sizes.gap else 0) +
                (sizes.toggle + sm_gap)
        else
            0;
        const right_chrome = (if (show_center_plus) sizes.toggle + xs_gap else 0) +
            wide_chrome +
            (if (!panels.absent.get(.right)) sizes.toggle else 0) +
            sizes.title_pad_left;
        const menu_w = if (crumbs.session_open) sizes.gap + sizes.toggle else 0;
        const sep_w = (if (crumbs.project.len > 0) sizes.crumb_separator else 0) +
            (if (show_owner_crumb) sizes.crumb_separator else 0);
        reserved = left_chrome + right_chrome + menu_w + sep_w;
    }
    const show_profile_lock = has_profile and
        strip_w >= ctx.metrics.px(480, 0) and
        (strip_w - reserved - prof_w) >= ctx.metrics.px(120, 0);
    if (show_profile_lock) reserved += prof_w;
    var proj_sizes = sizes;
    var sess_sizes = sizes;
    var sub_sizes = sizes;
    if (pixels) {
        const crumb_pad_x: f32 = @floatFromInt(ctx.metrics.space(.sm) * 2);
        const min_crumb = ctx.metrics.px(32, 0);
        const crumb_count: f32 = @floatFromInt(
            @as(u8, 1) +
                @intFromBool(crumbs.project.len > 0) +
                @intFromBool(show_owner_crumb),
        );
        const avail_crumbs = @max(@as(f32, 0), strip_w - reserved);
        const sub_nat: f32 = if (show_owner_crumb)
            @min(sizes.crumb_max, ctx.text_size(.ui, subagent_label).width + crumb_pad_x)
        else
            0;
        const proj_text_pre = if (crumbs.project_place.len > 0)
            crumbs.project_place
        else
            crumbs.project;
        const proj_branch_pre = if (show_proj_branch) crumbs.project_branch else "";
        const proj_nat: f32 = if (crumbs.project.len > 0) blk: {
            var w = ctx.text_size(.ui, proj_text_pre).width + crumb_pad_x;
            if (proj_branch_pre.len > 0) {
                w += ctx.metrics.gap(.sm) + ctx.text_size(.small, proj_branch_pre).width;
            }
            break :blk @min(sizes.crumb_max, w);
        } else 0;
        const sub_budget: f32 = if (show_owner_crumb)
            @min(sub_nat, @max(min_crumb, avail_crumbs / crumb_count))
        else
            0;
        const rem_after_sub = @max(@as(f32, 0), avail_crumbs - sub_budget);
        const proj_budget: f32 = if (crumbs.project.len > 0)
            @min(proj_nat, @max(min_crumb, rem_after_sub / 2))
        else
            0;
        const sess_budget = @min(
            sizes.crumb_max,
            @max(min_crumb, rem_after_sub - proj_budget),
        );
        proj_sizes.crumb_max = @min(sizes.crumb_max, @max(min_crumb, proj_budget));
        sess_sizes.crumb_max = sess_budget;
        sub_sizes.crumb_max = @min(sizes.crumb_max, @max(min_crumb, sub_budget));
    }
    const base_key = view_key.hash(.{ .title = .{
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
        .wide_actions = wide_actions,
        .can_back = app.nav_history.can_back(),
        .can_forward = app.nav_history.can_forward(),
    } });
    var key_hasher: std.hash.Wyhash = .init(base_key);
    std.hash.autoHash(&key_hasher, strip_w_q);
    std.hash.autoHash(&key_hasher, nav_visible);
    std.hash.autoHash(&key_hasher, show_proj_branch);
    std.hash.autoHash(&key_hasher, show_profile_lock);
    key_hasher.update(active_proj_info.name);
    std.hash.autoHash(&key_hasher, active_proj_info.strict);
    std.hash.autoHash(&key_hasher, drag.cm_expand.open);
    std.hash.autoHash(&key_hasher, drag.cm_expand.defaults);
    const key = key_hasher.final();
    // A replayed row keeps the crumb IDs of its last build in `menu`.
    if (try titan.view.begin(ctx, @src(), key)) {
        defer titan.view.end(ctx);
        // The window buttons float over the left of the strip when sidebar is closed.
        {
            var tree = elements.open(ctx);
            defer tree.close();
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
                const back_hit = try icon_box_disabled(
                    ctx,
                    @src(),
                    .chevron_left,
                    sizes.toggle,
                    false,
                    !app.nav_history.can_back(),
                    "hdr_nav_back",
                    if (app.nav_history.can_back()) "Back (⌘[)" else "No previous page",
                );
                if (back_hit.fired and app.nav_history.can_back()) action = .nav_back;
                const fwd_hit = try icon_box_disabled(
                    ctx,
                    @src(),
                    .chevron_right,
                    sizes.toggle,
                    false,
                    !app.nav_history.can_forward(),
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
            const proj_branch = if (show_proj_branch)
                crumbs.project_branch
            else
                "";
            const proj = try crumb_part(
                ctx,
                @src(),
                proj_sizes,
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
            sess_sizes,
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
                sub_sizes,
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
        if (show_profile_lock) {
            const prof_color: ColorToken = if (active_proj_info.strict) .warning else .muted;
            var prof_tree = elements.open(ctx);
            defer prof_tree.close();
            const prof_id = try ctx.make_id(@src(), .none);
            try kit.Gap.put_w(ctx, @src(), sm_gap);
            var prof_el = div().with_id(prof_id).tag("hdr_profile_lock").flex_row()
                .h(.{ .fixed = sizes.chip }).px(.toolbar_pad).gap(.xs).items_center()
                .rounded(.field);
            if (active_proj_info.strict) {
                prof_el = prof_el.child(kit.Icon.new(.lock).icon_size(.small)
                    .text_color(prof_color));
            }
            prof_el = prof_el.child(elements.text(prof_label).text_role(.small)
                .text_color(prof_color).whitespace_nowrap());
            try prof_tree.lower(ctx, prof_el);
            try titan.Tooltip.new(prof_id).text("Project credential profile")
                .side(.below).show(ctx);
        }
        const right = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).size_full()
            .items_center());
        drag.middle = try grow(ctx, @src());
        if (show_center_plus) {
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
            const cm_lit = drag.cm_expand.open or drag.cm_expand.defaults.any_on();
            const cm_hit = try icon_box(
                ctx,
                @src(),
                .expand_all,
                sizes.toggle,
                cm_lit,
                "hdr_cm_expand",
                "Codemode expand defaults (Codemode / Ran / Output)",
            );
            drag.cm_expand.anchor_id = cm_hit.id;
            if (cm_hit.fired) {
                drag.cm_expand.open = !drag.cm_expand.open;
                ctx.refresh(@src());
            }
            try kit.Gap.put_w(ctx, @src(), @floatFromInt(ctx.metrics.space(.xs)));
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
                        .h(.{ .fixed = sizes.toggle }).px(.toolbar_pad).gap(.xs).rounded(.round)
                        .items_center().bg(btw_fill)
                        .child(kit.Icon.new(.message_square).icon_size(.small)
                            .text_color(btw_color))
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
    if (pixels and wide_actions) {
        try draw_cm_expand_popover(ctx, &drag.cm_expand);
    } else if (drag.cm_expand.open) {
        drag.cm_expand.open = false;
        drag.cm_expand.overlay_id = .none;
    }
    return action;
}

const ProjectProfileInfo = struct {
    name: []const u8 = "",
    strict: bool = false,
};

fn active_project_profile(app: *const App) ProjectProfileInfo {
    const root = app.project_root();
    if (root.len == 0) return .{};
    for (app.side.projects[0..app.side.project_count]) |*proj| {
        if (std.mem.eql(u8, proj.cwd.get(), root)) {
            return .{ .name = proj.profile_name.get(), .strict = proj.strict_isolation };
        }
    }
    return .{};
}

fn draw_cm_expand_popover(ctx: *Context, cm: *CmExpandState) Error!void {
    const anchor = ctx.find_tag("hdr_cm_expand") orelse {
        cm.open = false;
        cm.overlay_id = .none;
        return;
    };
    const pop_w = @min(
        ctx.metrics.px(274, 34),
        @max(ctx.metrics.px(200, 24), ctx.metrics.size.width - ctx.metrics.px(16, 2)),
    );
    const pop_h = ctx.metrics.px(246, 12);
    const res = try titan.Popover.new()
        .tag("cm_expand_popover")
        .side(.below)
        .align_to(.end)
        .width(pop_w)
        .height(pop_h)
        .begin(ctx, @src(), anchor, &cm.open);
    if (res.card == null) {
        cm.overlay_id = .none;
        return;
    }
    defer res.end(ctx);
    cm.overlay_id = res.card.?;

    var tree = elements.open(ctx);
    defer tree.close();
    var body = try tree.begin(ctx, div().at(@src()).flex_col().size_full().p(.lg).gap(.md));
    defer body.end(ctx);
    var hdr = try tree.begin(ctx, div().at(@src()).flex_row().w(.grow).items_center().gap(.sm));
    try hdr.lower(ctx, elements.text("Always Expand").text_role(.bold).text_color(.strong)
        .whitespace_nowrap());
    try hdr.lower(ctx, div().flex_1());
    try hdr.lower(ctx, elements.text("Codemode cards").text_role(.small).text_color(.muted)
        .whitespace_nowrap());
    hdr.end(ctx);

    try tree.lower(ctx, kit.Rule.h(kit.Rule.hairline(ctx)).id("cm_exp_r1").bg(.border_variant));

    var all_on = cm.defaults.all_on();
    if (try draw_cm_expand_row(
        ctx,
        @src(),
        0,
        "Codemode + Ran + Output",
        "Expand all three sections",
        &all_on,
        "cm_expand_all",
    )) {
        cm.defaults.set_all(all_on);
        ctx.refresh(@src());
    }

    try tree.lower(ctx, kit.Rule.h(kit.Rule.hairline(ctx)).id("cm_exp_r2").bg(.border_variant));

    if (try draw_cm_expand_row(
        ctx,
        @src(),
        1,
        "Codemode",
        "Lua script body",
        &cm.defaults.codemode,
        "cm_expand_code",
    )) ctx.refresh(@src());
    if (try draw_cm_expand_row(
        ctx,
        @src(),
        2,
        "Ran",
        "Executed calls & diffs",
        &cm.defaults.ran,
        "cm_expand_ran",
    )) ctx.refresh(@src());
    if (try draw_cm_expand_row(
        ctx,
        @src(),
        3,
        "Output",
        "Return tables & logs",
        &cm.defaults.output,
        "cm_expand_output",
    )) ctx.refresh(@src());
}

fn draw_cm_expand_row(
    ctx: *Context,
    comptime src: SourceLocation,
    row_idx: usize,
    title: []const u8,
    subtitle: []const u8,
    on: *bool,
    tag: []const u8,
) Error!bool {
    const base = (row_idx + 1) * 16;
    var tree = elements.open(ctx);
    defer tree.close();
    var col = try tree.begin(ctx, div().key(base).flex_col().w(.grow).gap(.xs));
    var top = try col.begin(ctx, div().key(base + 1).flex_row().w(.grow)
        .items_center().gap(.md));
    const flipped = try kit.Toggle.draw(ctx, src, title, on, .{
        .tag = tag,
        .size = .compact,
        .label_placement = .before,
        .hint = subtitle,
    });
    top.end(ctx);
    try col.lower(ctx, elements.text(subtitle).key(base + 2).text_role(.small)
        .text_color(.muted).whitespace_nowrap());
    col.end(ctx);
    return flipped;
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
    return icon_box_disabled(ctx, src, icon, size, on, false, tag, tip);
}

fn icon_box_disabled(
    ctx: *Context,
    src: SourceLocation,
    icon: Icon,
    size: f32,
    on: bool,
    disabled: bool,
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
        .disabled = disabled,
    });
    return .{ .id = id, .fired = hit.fired() };
}
