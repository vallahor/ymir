//! Workbench v2 Workflows Studio panels: Workflows Sidebar, `+ New Workflow` Creation Flow,
//! Enhanced Visual Lanes + Nodes Board, Stage Inspector, and Live `.zon` Preview.
//! Uses calm Targino semantic tokens via `titan.themes.tokens_of(&ctx.options.theme)`.
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const icon_picker = @import("../settings/icon_picker.zig");
const Studio = @import("Studio.zig");
const vg = @import("visual_graph.zig");

const wire = ymir_client.wire;
const elements = titan.elements;
const div = elements.div;
const components = titan.components;
const Allocator = std.mem.Allocator;
const Context = titan.Context;
const Error = titan.context.Error;
const Icon = titan.command.Icon;

const SIDEBAR_WIDTH: f32 = 224;
const TAG_BYTES_MAX = 64;

const SPLIT_LABELS = [_][]const u8{ "Graph", "Split + .zon", ".zon Code" };
const INSP_LABELS = [_][]const u8{ "Stage", "Prompt / Task", "Routing" };
const KIND_LABELS = [_][]const u8{ "agent", "check", "gate", "parallel", "workflow" };
const ROLE_LABELS = [_][]const u8{
    "code",
    "fix",
    "review",
    "investigate",
    "design",
    "docs",
    "integrate",
    "eval",
    "summarize",
};
const POLICY_LABELS = [_][]const u8{ "all_ok", "any_ok" };
const EFFORT_LABELS = [_][]const u8{ "low", "medium", "high", "xhigh" };
const CREATE_TIERS = [_][]const u8{ "Project", "User" };

fn tag_of(buf: *[TAG_BYTES_MAX]u8, prefix: []const u8, index: usize) []const u8 {
    return std.mem.print(buf, "{s}.{d}", .{ prefix, index }) catch prefix;
}

fn edit_buf(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    comptime cap: usize,
    buf: *vg.Buf(cap),
    field: titan.TextField,
) Error!bool {
    var next = buf.bytes;
    var text_buf: titan.TextField.TextBuffer = .{ .bytes = &next, .len = buf.len };
    const edited = try field.value(&text_buf).show(ctx, src);
    if (edited.changed) {
        buf.bytes = next;
        buf.len = text_buf.len;
        ctx.refresh(src);
    }
    return edited.changed;
}

fn calm_pill(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    key: u64,
    text: []const u8,
    bg: titan.command.Rgba,
    border: titan.command.Rgba,
    fg: titan.command.Rgba,
) Error!void {
    var p_tree = elements.open(ctx);
    const p = try p_tree.begin_free(ctx, div().at(src).key(key)
        .px(.xs).rounded(.inner).border_1()
        .fill_override(bg).border_rgba(border));
    defer p.end(ctx);
    _ = try titan.label(ctx, @src(), text, .{
        .role = .small,
        .ink_override = fg,
        .wrap = .none,
    });
}

fn stage_icon(stage: *const vg.VisualStage) ?Icon {
    return switch (stage.icon) {
        .none => null,
        .icon => |ic| ic,
        .inherit => switch (stage.kind) {
            .agent => switch (stage.role) {
                .design => .list_todo,
                .review => .git_pull_request,
                .investigate => .eye,
                .eval => .triangle,
                .fix => .bug,
                .docs => .diamond,
                .integrate => .layers,
                .summarize => .sparkles,
                .code => .bot,
            },
            .check => .circle_check,
            .gate => .lock,
            .parallel => .layers,
            .workflow => .box,
        },
    };
}

/// Left sidebar rail listing workflows grouped by Project (.ymir/workflows) vs Bundled,
/// search/filter input, active selection indicator, and `+ New` creation button.
pub fn draw_sidebar(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const width = ctx.metrics.px(SIDEBAR_WIDTH, 24);
    var rail_tree = elements.open(ctx);
    const rail = try rail_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_sidebar").flex_col()
        .w(.{ .fixed = width }).h(.grow).min_h(0)
        .border_1().border_sides(.{ .right = true })
        .fill_override(tokens.sidebar_bg).border_rgba(tokens.border_soft));
    defer rail.end(ctx);

    // Sidebar header: Workflows + `+ New`
    {
        var hdr_tree = elements.open(ctx);
        const hdr = try hdr_tree.begin_free(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().p(.sm).gap(.xs)
            .border_1().border_sides(.{ .bottom = true }).border_rgba(tokens.border_soft));
        defer hdr.end(ctx);

        _ = try titan.label(ctx, @src(), "Workflows", .{
            .role = .small,
            .ink_override = tokens.strong,
            .wrap = .none,
        });
        try titan.spacer(ctx, @src(), .none);

        if (try titan.Button.draw(ctx, @src(), "+ New", .{
            .tag = "workflows_new_btn",
            .variant = .primary,
            .size = .compact,
            .role = .small,
        })) {
            studio.visual.open_create();
            ctx.refresh(@src());
        }
    }

    // Sidebar filter input
    {
        var sf_tree = elements.open(ctx);
        const sf = try sf_tree.begin_free(ctx, div().at(@src())
            .w(.grow).px(.sm).pt(.sm).pb(.xs));
        defer sf.end(ctx);
        _ = try edit_buf(ctx, @src(), 64, &studio.visual.sidebar_filter, titan.TextField
            .new(.none).tag("workflows_sidebar_search").label("Filter workflows")
            .placeholder("Filter workflows…"));
    }

    // Grouped workflow list
    {
        var list_tree = elements.open(ctx);
        const list = try list_tree.begin_free(ctx, div().at(@src())
            .tag("workflows_sidebar_list").flex_col().w(.grow).h(.grow).min_h(0)
            .px(.sm).pb(.sm).gap(.xs).overflow_y_scroll());
        defer list.end(ctx);

        const q = std.mem.trim(u8, studio.visual.sidebar_filter.get(), " \t");
        const active_name = studio.builder.name.get();
        const active_tier = studio.builder.tier;

        _ = try titan.label(ctx, @src(), "PROJECT · .ymir/workflows/", .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });

        var proj_shown: usize = 0;
        for (studio.entries(), 0..) |*entry, idx| {
            if (entry.tier == .bundled) continue;
            if (q.len > 0 and std.ascii.findIgnoreCase(entry.name, q) == null) continue;
            proj_shown += 1;
            const is_active = studio.builder.loaded and entry.tier == active_tier and
                std.mem.eql(u8, entry.name, active_name);
            try draw_sidebar_item(studio, ctx, entry, idx, is_active);
        }
        // Show newly created unsaved workflow in Project section if not yet saved to catalog
        if (studio.builder.loaded and studio.builder.tier != .bundled) {
            var in_cat = false;
            for (studio.entries()) |*entry| {
                const same_tier = entry.tier == studio.builder.tier;
                if (same_tier and std.mem.eql(u8, entry.name, active_name)) {
                    in_cat = true;
                    break;
                }
            }
            if (!in_cat and (q.len == 0 or std.ascii.findIgnoreCase(active_name, q) != null)) {
                proj_shown += 1;
                var row_tree = elements.open(ctx);
                const row_box = try row_tree.begin_free(ctx, div().at(@src())
                    .tag("workflows_sidebar_draft").flex_row().w(.grow).items_center()
                    .px(.sm).py(.xs).gap(.xs).rounded(.field).border_1()
                    .fill_override(tokens.selection).border_rgba(tokens.border_focus));
                defer row_box.end(ctx);
                _ = try titan.label(ctx, @src(), Icon.diamond.glyph(), .{
                    .icon = .diamond,
                    .icon_size = .small,
                    .ink_override = tokens.accent,
                    .wrap = .none,
                });
                try components.CutLabel.show(
                    ctx,
                    @src(),
                    active_name,
                    .{ .role = .small, .color = .strong },
                );
                try calm_pill(
                    ctx,
                    @src(),
                    0,
                    "draft",
                    tokens.badge_accent_bg,
                    tokens.badge_accent_border,
                    tokens.badge_accent_fg,
                );
            }
        }
        if (proj_shown == 0) {
            _ = try titan.label(ctx, @src(), "No project workflows", .{
                .role = .small,
                .ink_override = tokens.faint,
            });
        }

        _ = try titan.label(ctx, @src(), "BUNDLED", .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });

        var bundled_shown: usize = 0;
        for (studio.entries(), 0..) |*entry, idx| {
            if (entry.tier != .bundled) continue;
            if (q.len > 0 and std.ascii.findIgnoreCase(entry.name, q) == null) continue;
            bundled_shown += 1;
            const is_active = studio.builder.loaded and entry.tier == active_tier and
                std.mem.eql(u8, entry.name, active_name);
            try draw_sidebar_item(studio, ctx, entry, idx, is_active);
        }
        if (bundled_shown == 0) {
            _ = try titan.label(ctx, @src(), "No bundled workflows", .{
                .role = .small,
                .ink_override = tokens.faint,
            });
        }
    }

    // Sidebar footer: Duplicate action
    if (studio.builder.loaded) {
        var foot_tree = elements.open(ctx);
        const foot = try foot_tree.begin_free(ctx, div().at(@src())
            .flex_row().w(.grow).p(.sm).gap(.xs)
            .border_1().border_sides(.{ .top = true }).border_rgba(tokens.border_soft));
        defer foot.end(ctx);

        if (try titan.Button.draw(ctx, @src(), "Duplicate", .{
            .tag = "workflows_sidebar_dup",
            .variant = .secondary,
            .size = .compact,
            .role = .small,
        })) {
            studio.duplicate_current(gpa) catch |err| switch (err) {
                error.OutOfMemory => studio.say(.danger, "Out of memory", .{}),
            };
            ctx.refresh(@src());
        }
    }
}

fn draw_sidebar_item(
    studio: *Studio,
    ctx: *Context,
    entry: *const wire.WorkflowCatalogEntry,
    index: usize,
    active: bool,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const id = try ctx.make_id(@src(), .{ .number = index });
    const hit = try titan.element.interact(ctx, @src(), id, .{});
    const bg = if (active)
        tokens.selection
    else if (hit.hovered)
        tokens.hover
    else
        tokens.sidebar_bg;
    const border = if (active)
        tokens.border_focus
    else
        tokens.sidebar_bg;

    var tag_buf: [TAG_BYTES_MAX]u8 = undefined;
    {
        var r_tree = elements.open(ctx);
        const r = try r_tree.begin_free(ctx, div().at(@src()).with_id(id)
            .hit(hit).tag(tag_of(&tag_buf, "workflows_rail_item", index))
            .semantic(.button).accessible_label(entry.name)
            .flex_row().w(.grow).items_center().px(.sm).py(.xs).gap(.xs)
            .rounded(.field).border_1()
            .fill_override(bg).border_rgba(border));
        defer r.end(ctx);

        _ = try titan.label(ctx, @src(), Icon.diamond.glyph(), .{
            .icon = .diamond,
            .icon_size = .small,
            .ink_override = if (active) tokens.accent else tokens.faint,
            .wrap = .none,
        });
        try components.CutLabel.show(ctx, @src(), entry.name, .{
            .role = .small,
            .color = if (active) .strong else .muted,
        });
        if (entry.parse_error != null) {
            try calm_pill(
                ctx,
                @src(),
                index,
                "err",
                tokens.badge_danger_bg,
                tokens.badge_danger_border,
                tokens.badge_danger_fg,
            );
        } else if (entry.tier == .user) {
            try calm_pill(
                ctx,
                @src(),
                index,
                "user",
                tokens.badge_neutral_bg,
                tokens.badge_neutral_border,
                tokens.badge_neutral_fg,
            );
        }
    }
    if (hit.fired()) {
        studio.visual.create_open = false;
        studio.request_open(entry.name, entry.tier);
        ctx.refresh(@src());
    }
}

/// Inline `+ New Workflow` creation flow with template presets (Lane / Fanout / Review / Custom),
/// name, description, tier, and Reusable Icon Picker.
pub fn draw_create_panel(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const v = &studio.visual;

    var card_tree = elements.open(ctx);
    const card = try card_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_create_panel").flex_col().w(.grow).p(.md).gap(.sm)
        .rounded(.card).border_1()
        .fill_override(tokens.surface_2).border_rgba(tokens.border_focus));
    defer card.end(ctx);

    // Header
    {
        var h_tree = elements.open(ctx);
        const h = try h_tree.begin_free(
            ctx,
            div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
        );
        defer h.end(ctx);
        _ = try titan.label(ctx, @src(), "New Workflow (.zon)", .{
            .role = .ui,
            .ink_override = tokens.strong,
        });
        try titan.spacer(ctx, @src(), .none);
        if (try titan.Button.draw(ctx, @src(), "Cancel", .{
            .tag = "workflows_create_cancel",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            v.create_open = false;
            ctx.refresh(@src());
            return;
        }
    }

    // Template preset cards
    _ = try titan.label(ctx, @src(), "Template Preset", .{
        .role = .small,
        .ink_override = tokens.muted,
    });
    {
        var row_tree = elements.open(ctx);
        const r = try row_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).gap(.xs));
        defer r.end(ctx);

        for (std.enums.values(vg.TemplateKind), 0..) |tpl, idx| {
            const active = v.create_template == tpl;
            const cid = try ctx.make_id(@src(), .{ .number = idx });
            const hit = try titan.element.interact(ctx, @src(), cid, .{});
            const bg = if (active)
                tokens.selection
            else if (hit.hovered)
                tokens.hover
            else
                tokens.canvas;
            const border = if (active)
                tokens.accent
            else if (hit.hovered)
                tokens.border_focus
            else
                tokens.border_soft;

            var tbuf: [TAG_BYTES_MAX]u8 = undefined;
            const tag = std.mem.print(
                &tbuf,
                "workflows_tpl_{s}",
                .{@tagName(tpl)},
            ) catch "workflows_tpl";
            {
                var c_tree = elements.open(ctx);
                const c = try c_tree.begin_free(ctx, div().at(@src()).with_id(cid)
                    .hit(hit).tag(tag).semantic(.button).accessible_label(tpl.label())
                    .flex_col().w(.grow).p(.sm).gap(.xs)
                    .rounded(.field).border_1()
                    .fill_override(bg).border_rgba(border));
                defer c.end(ctx);

                _ = try titan.label(ctx, @src(), tpl.label(), .{
                    .role = .small,
                    .ink_override = tokens.strong,
                    .wrap = .none,
                });
                _ = try titan.label(ctx, @src(), tpl.summary(), .{
                    .role = .small,
                    .ink_override = tokens.muted,
                });
            }
            if (hit.fired()) {
                v.create_template = tpl;
                ctx.refresh(@src());
            }
        }
    }

    // Name + Tier row
    {
        var f1_tree = elements.open(ctx);
        const f1 = try f1_tree.begin_free(
            ctx,
            div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
        );
        defer f1.end(ctx);

        _ = try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &v.create_name, titan.TextField
            .new(.none).tag("workflows_create_name").label("Workflow name")
            .placeholder("feature_lane"));

        var tier_idx: u32 = if (v.create_tier == .user) 1 else 0;
        if (try titan.Segmented.new(&tier_idx, &CREATE_TIERS)
            .tag("workflows_create_tier")
            .accessible_label("Workflow location")
            .show(ctx, @src()))
        {
            v.create_tier = if (tier_idx == 1) .user else .project;
            ctx.refresh(@src());
        }
    }

    // Description
    _ = try edit_buf(ctx, @src(), vg.TEXT_BYTES_MAX, &v.create_desc, titan.TextField
        .new(.none).tag("workflows_create_desc").label("Description")
        .placeholder("Short description of what this workflow runs"));

    // Workflow Icon Picker
    _ = try icon_picker.draw(ctx, @src(), &v.create_icon, &v.create_icon_state, .{
        .tag = "workflows_create_icon",
        .allow_inherit = true,
        .inherit_label = "Default workflow icon",
        .title = "Workflow icon",
        .compact = true,
    });

    // Footer action
    {
        var act_tree = elements.open(ctx);
        const act = try act_tree.begin_free(
            ctx,
            div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
        );
        defer act.end(ctx);
        try titan.spacer(ctx, @src(), .none);
        if (try titan.Button.draw(ctx, @src(), "Create & Edit", .{
            .tag = "workflows_create_submit",
            .variant = .primary,
        })) {
            _ = studio.create_from_template(gpa) catch |err| switch (err) {
                error.OutOfMemory => studio.say(.danger, "Out of memory", .{}),
            };
            ctx.refresh(@src());
        }
    }
}

/// Top builder view controls: Graph / Split + .zon / .zon Code switcher, stage add buttons,
/// zoom HUD, Copy .zon.
pub fn draw_board_toolbar(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const v = &studio.visual;
    const read_only = studio.builder.read_only() or !v.lossless;
    var bar_tree = elements.open(ctx);
    const bar = try bar_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_board_toolbar").flex_row().w(.grow).items_center()
        .p(.xs).gap(.sm).rounded(.field).border_1()
        .fill_override(tokens.surface_2).border_rgba(tokens.border_soft));
    defer bar.end(ctx);

    var split_idx: u32 = @backingInt(v.split_mode);
    if (try titan.Segmented.new(&split_idx, &SPLIT_LABELS)
        .tag("workflows_split_mode")
        .accessible_label("Builder view mode")
        .show(ctx, @src()))
    {
        v.split_mode = @fromBackingInt(@as(u8, @intCast(split_idx)));
        ctx.refresh(@src());
    }

    if (!read_only) {
        const adds = [_]struct { kind: vg.StageKind, label: []const u8, tag: []const u8 }{
            .{ .kind = .agent, .label = "+ Agent", .tag = "workflows_add_agent" },
            .{ .kind = .check, .label = "+ Check", .tag = "workflows_add_check" },
            .{ .kind = .gate, .label = "+ Gate", .tag = "workflows_add_gate" },
            .{ .kind = .parallel, .label = "+ Parallel", .tag = "workflows_add_parallel" },
        };
        for (adds, 0..) |item, idx| {
            if (try titan.Button.draw(ctx, @src(), item.label, .{
                .key = .{ .number = idx },
                .tag = item.tag,
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                if (v.add_stage(item.kind)) {
                    studio.apply_visual_to_source(gpa) catch |err| switch (err) {
                        error.OutOfMemory => studio.say(.danger, "Out of memory", .{}),
                    };
                    ctx.refresh(@src());
                }
            }
        }
    }

    try titan.spacer(ctx, @src(), .none);

    // Zoom HUD (- 100% + Fit)
    if (v.split_mode != .code) {
        var hud_tree = elements.open(ctx);
        const hud = try hud_tree.begin_free(ctx, div().at(@src())
            .tag("workflows_zoom_hud").flex_row().items_center().gap(.xs)
            .px(.xs).rounded(.inner).border_1()
            .fill_override(tokens.canvas).border_rgba(tokens.border_soft));
        defer hud.end(ctx);

        if (try titan.Button.draw(ctx, @src(), "-", .{
            .tag = "workflows_zoom_out",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            v.zoom_step(-10);
            ctx.refresh(@src());
        }
        var z_buf: [12]u8 = undefined;
        const z_txt = std.mem.print(&z_buf, "{d}%", .{v.zoom_pct}) catch "100%";
        if (try titan.Button.draw(ctx, @src(), z_txt, .{
            .tag = "workflows_zoom_reset",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            v.reset_camera();
            ctx.refresh(@src());
        }
        if (try titan.Button.draw(ctx, @src(), "+", .{
            .tag = "workflows_zoom_in",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            v.zoom_step(10);
            ctx.refresh(@src());
        }
        if (try titan.Button.draw(ctx, @src(), "Fit", .{
            .tag = "workflows_zoom_fit",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            v.reset_camera();
            ctx.refresh(@src());
        }
    }

    if (try titan.Button.draw(ctx, @src(), "Copy .zon", .{
        .tag = "workflows_copy_zon",
        .variant = .subtle,
        .size = .compact,
        .role = .small,
    })) {
        try ctx.copy(studio.builder.source.text());
        studio.say(.success, "Copied .zon source to clipboard", .{});
        ctx.refresh(@src());
    }
}

/// Live client-side graph validation banner matching `validateWorkflowGraph`.
pub fn draw_validation_banner(studio: *Studio, ctx: *Context) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const v = &studio.visual;
    var diags_buf: [vg.DIAG_MAX]vg.Diag = undefined;
    const diags = v.validate(&diags_buf);

    var banner_tree = elements.open(ctx);
    const banner = try banner_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_validation_banner").flex_col().w(.grow).px(.sm).py(.xs).gap(.xs)
        .rounded(.field).border_1()
        .fill_override(if (diags.len == 0) tokens.badge_success_bg else tokens.badge_danger_bg)
        .border_rgba(
        if (diags.len == 0) tokens.badge_success_border else tokens.badge_danger_border,
    ));
    defer banner.end(ctx);

    if (diags.len == 0) {
        var ok_buf: [64]u8 = undefined;
        const ok_txt = std.mem.print(&ok_buf, "Graph valid · {d} stage{s} · entry: {s}", .{
            v.stage_count,
            if (v.stage_count == 1) "" else "s",
            if (v.entry.len > 0) v.entry.get() else "-",
        }) catch "Graph valid";
        _ = try titan.label(ctx, @src(), ok_txt, .{
            .role = .small,
            .ink_override = tokens.badge_success_fg,
        });
        return;
    }

    for (diags, 0..) |*d, idx| {
        var r_tree = elements.open(ctx);
        const r = try r_tree.begin_free(ctx, div().at(@src()).key(idx)
            .flex_row().w(.grow).items_center().gap(.sm));
        defer r.end(ctx);
        _ = try titan.label(ctx, @src(), d.message.get(), .{
            .role = .small,
            .ink_override = tokens.badge_danger_fg,
        });
        if (d.stage_idx) |target_idx| {
            try titan.spacer(ctx, @src(), .none);
            var tbuf: [TAG_BYTES_MAX]u8 = undefined;
            if (try titan.Button.draw(ctx, @src(), "Inspect", .{
                .key = .{ .number = idx },
                .tag = tag_of(&tbuf, "workflows_diag_jump", idx),
                .variant = .link,
                .size = .compact,
                .role = .small,
            })) {
                v.selected = target_idx;
                ctx.refresh(@src());
            }
        }
    }
}

/// Visual Lanes + Nodes Board with clickable stage cards, role/kind/model/effort chips,
/// directed `on ok →` / `on fail →` transition badges, and reorder/remove controls.
pub fn draw_visual_board(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const v = &studio.visual;
    const read_only = studio.builder.read_only() or !v.lossless;

    var board_tree = elements.open(ctx);
    const board = try board_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_board").flex_col().w(.grow).h(.grow).min_w(0).min_h(0)
        .p(.sm).gap(.sm).rounded(.card).border_1().overflow_y_scroll()
        .fill_override(tokens.canvas).border_rgba(tokens.border_soft));
    defer board.end(ctx);

    if (!v.lossless and studio.builder.loaded and !studio.builder.read_only()) {
        var lock_tree = elements.open(ctx);
        const lock_bar = try lock_tree.begin_free(ctx, div().at(@src())
            .tag("workflows_visual_locked").flex_row().w(.grow).items_center().gap(.sm)
            .px(.sm).py(.xs).rounded(.field).border_1()
            .fill_override(tokens.badge_warn_bg).border_rgba(tokens.badge_warn_border));
        defer lock_bar.end(ctx);
        _ = try titan.label(
            ctx,
            @src(),
            "Visual preview only — edit in .zon Code to preserve advanced fields.",
            .{ .role = .small, .ink_override = tokens.badge_warn_fg },
        );
        try titan.spacer(ctx, @src(), .none);
        if (try titan.Button.draw(ctx, @src(), "Edit .zon Code", .{
            .tag = "workflows_open_code_mode",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            v.split_mode = .code;
            ctx.refresh(@src());
        }
    }

    try draw_validation_banner(studio, ctx);
    if (v.stage_count == 0) {
        const empty_note = "No stages yet — click + Agent, + Check, or + Gate above.";
        _ = try titan.label(ctx, @src(), empty_note, .{
            .role = .small,
            .ink_override = tokens.muted,
        });
        return;
    }

    // Group stages visually into Execution / Fanout / Gate lanes in index order.
    const Lane = struct {
        title: []const u8,
        subtitle: []const u8,
        kind_filter: enum { execution, fanout, gate },
    };
    const lanes = [_]Lane{
        .{
            .title = "Execution Lane",
            .subtitle = "Agents, checks & subworkflows",
            .kind_filter = .execution,
        },
        .{
            .title = "Parallel Fanout Lane",
            .subtitle = "Isolated parallel workers",
            .kind_filter = .fanout,
        },
        .{
            .title = "Approval & Gate Lane",
            .subtitle = "Human decisions & merge gates",
            .kind_filter = .gate,
        },
    };

    for (lanes, 0..) |lane, lane_idx| {
        var count_in_lane: usize = 0;
        for (v.slice()) |*st| {
            const match = switch (lane.kind_filter) {
                .execution => st.kind == .agent or st.kind == .check or st.kind == .workflow,
                .fanout => st.kind == .parallel,
                .gate => st.kind == .gate,
            };
            if (match) count_in_lane += 1;
        }
        if (count_in_lane == 0) continue;

        var lane_tree = elements.open(ctx);
        const lane_card = try lane_tree.begin_free(ctx, div().at(@src()).key(lane_idx)
            .flex_col().w(.grow).p(.sm).gap(.sm).rounded(.card).border_1()
            .fill_override(tokens.surface_2).border_rgba(tokens.border_soft));
        defer lane_card.end(ctx);

        // Lane header
        {
            var lh_tree = elements.open(ctx);
            const lh = try lh_tree.begin_free(
                ctx,
                div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
            );
            defer lh.end(ctx);
            _ = try titan.label(ctx, @src(), lane.title, .{
                .role = .small,
                .ink_override = tokens.strong,
                .wrap = .none,
            });
            _ = try titan.label(ctx, @src(), lane.subtitle, .{
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);
            var c_buf: [20]u8 = undefined;
            const c_txt = std.mem.print(&c_buf, "{d} node{s}", .{
                count_in_lane,
                if (count_in_lane == 1) "" else "s",
            }) catch "";
            try calm_pill(
                ctx,
                @src(),
                lane_idx,
                c_txt,
                tokens.badge_neutral_bg,
                tokens.badge_neutral_border,
                tokens.badge_neutral_fg,
            );
        }

        // Stage node cards in this lane
        for (v.slice(), 0..) |*stage, idx| {
            const match = switch (lane.kind_filter) {
                .execution => stage.kind == .agent or stage.kind == .check or
                    stage.kind == .workflow,
                .fanout => stage.kind == .parallel,
                .gate => stage.kind == .gate,
            };
            if (!match) continue;

            if (try draw_stage_card(studio, ctx, stage, idx, read_only)) {
                studio.apply_visual_to_source(gpa) catch |err| switch (err) {
                    error.OutOfMemory => studio.say(.danger, "Out of memory", .{}),
                };
                ctx.refresh(@src());
                return;
            }
        }
    }
}

fn draw_stage_card(
    studio: *Studio,
    ctx: *Context,
    stage: *const vg.VisualStage,
    index: usize,
    read_only: bool,
) Error!bool {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const v = &studio.visual;
    const selected = v.selected == index;
    const is_entry = std.mem.eql(u8, v.entry.get(), stage.id.get());

    const card_id = try ctx.make_id(@src(), .{ .number = index });
    const hit = try titan.element.interact(ctx, @src(), card_id, .{});
    const card_bg = if (selected)
        tokens.selection
    else if (hit.hovered)
        tokens.hover
    else
        tokens.raised;
    const card_border = if (selected)
        tokens.accent
    else if (hit.hovered)
        tokens.border_focus
    else
        tokens.border;

    var tag_buf: [TAG_BYTES_MAX]u8 = undefined;
    var mutated = false;

    {
        var c_tree = elements.open(ctx);
        const card = try c_tree.begin_free(ctx, div().at(@src()).with_id(card_id)
            .hit(hit).tag(tag_of(&tag_buf, "workflows_stage", index))
            .flex_col().w(.grow).p(.sm).gap(.xs).rounded(.card).border_1()
            .fill_override(card_bg).border_rgba(card_border));
        defer card.end(ctx);

        // Top row: icon + id + kind badge + role badge + entry badge + quick actions
        {
            var top_tree = elements.open(ctx);
            const top = try top_tree.begin_free(ctx, div().at(@src())
                .flex_row().w(.grow).items_center().gap(.xs));
            defer top.end(ctx);

            if (stage_icon(stage)) |ic| {
                _ = try titan.label(ctx, @src(), ic.glyph(), .{
                    .icon = ic,
                    .icon_size = .small,
                    .ink_override = tokens.accent,
                    .wrap = .none,
                });
            }
            _ = try titan.label(ctx, @src(), stage.id.get(), .{
                .role = .ui,
                .ink_override = tokens.strong,
                .wrap = .none,
            });

            // Kind badge
            const kb = switch (stage.kind) {
                .agent => .{
                    tokens.badge_accent_bg,
                    tokens.badge_accent_border,
                    tokens.badge_accent_fg,
                },
                .check => .{
                    tokens.badge_success_bg,
                    tokens.badge_success_border,
                    tokens.badge_success_fg,
                },
                .gate => .{ tokens.badge_warn_bg, tokens.badge_warn_border, tokens.badge_warn_fg },
                .parallel => .{ tokens.purple_soft, tokens.border_focus, tokens.purple },
                .workflow => .{
                    tokens.badge_neutral_bg,
                    tokens.badge_neutral_border,
                    tokens.badge_neutral_fg,
                },
            };
            var kind_buf: [24]u8 = undefined;
            const kind_txt = std.mem.print(
                &kind_buf,
                ".{s}",
                .{stage.kind.label()},
            ) catch stage.kind.label();
            try calm_pill(ctx, @src(), index * 4, kind_txt, kb[0], kb[1], kb[2]);

            if (stage.kind == .agent) {
                try calm_pill(
                    ctx,
                    @src(),
                    index * 4 + 1,
                    stage.role.label(),
                    tokens.badge_neutral_bg,
                    tokens.badge_neutral_border,
                    tokens.badge_neutral_fg,
                );
            } else if (stage.kind == .parallel) {
                var br_buf: [24]u8 = undefined;
                const br_lbl = std.mem.print(
                    &br_buf,
                    "{d} branches",
                    .{@max(stage.branch_count, 1)},
                ) catch "parallel";
                try calm_pill(
                    ctx,
                    @src(),
                    index * 4 + 1,
                    br_lbl,
                    tokens.badge_neutral_bg,
                    tokens.badge_neutral_border,
                    tokens.badge_neutral_fg,
                );
            }
            if (is_entry) {
                try calm_pill(
                    ctx,
                    @src(),
                    index * 4 + 2,
                    "entry",
                    tokens.badge_success_bg,
                    tokens.badge_success_border,
                    tokens.badge_success_fg,
                );
            }

            try titan.spacer(ctx, @src(), .none);

            if (!read_only) {
                var b_up: [TAG_BYTES_MAX]u8 = undefined;
                if (try titan.Button.draw(ctx, @src(), "‹", .{
                    .key = .{ .number = index * 3 },
                    .tag = tag_of(&b_up, "workflows_stage_prev", index),
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                    .disabled = index == 0,
                })) {
                    mutated = v.reorder_stage(index, -1);
                }
                var b_dn: [TAG_BYTES_MAX]u8 = undefined;
                if (try titan.Button.draw(ctx, @src(), "›", .{
                    .key = .{ .number = index * 3 + 1 },
                    .tag = tag_of(&b_dn, "workflows_stage_next", index),
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                    .disabled = index + 1 >= v.stage_count,
                })) {
                    mutated = v.reorder_stage(index, 1);
                }
                var b_rm: [TAG_BYTES_MAX]u8 = undefined;
                if (try titan.Button.draw(ctx, @src(), "×", .{
                    .key = .{ .number = index * 3 + 2 },
                    .tag = tag_of(&b_rm, "workflows_stage_del", index),
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                    .disabled = v.stage_count <= 1,
                })) {
                    mutated = v.delete_stage(index);
                }
            }
        }

        // Subtitle / task / question line
        const summary = switch (stage.kind) {
            .gate => stage.question.get(),
            .check => stage.of.get(),
            .workflow => stage.workflow_ref.get(),
            .parallel => if (stage.branch_count > 0)
                stage.branches[0].task.get()
            else
                stage.task.get(),
            .agent => stage.task.get(),
        };
        if (summary.len > 0) {
            try components.CutLabel.show(ctx, @src(), summary, .{
                .role = .small,
                .color = .muted,
            });
        }

        // Metadata + Directed transitions footer
        {
            var foot_tree = elements.open(ctx);
            const foot = try foot_tree.begin_free(ctx, div().at(@src())
                .flex_row().w(.grow).items_center().pt(.xs).gap(.xs)
                .border_1().border_sides(.{ .top = true }).border_rgba(tokens.border_soft));
            defer foot.end(ctx);

            if (stage.model.len > 0) {
                try calm_pill(
                    ctx,
                    @src(),
                    0,
                    stage.model.get(),
                    tokens.canvas,
                    tokens.border_soft,
                    tokens.muted,
                );
            }
            if (stage.kind == .agent) {
                var ef_buf: [16]u8 = undefined;
                const ef = std.mem.print(
                    &ef_buf,
                    ".{s}",
                    .{stage.effort.label()},
                ) catch stage.effort.label();
                try calm_pill(ctx, @src(), 1, ef, tokens.canvas, tokens.border_soft, tokens.muted);
                try calm_pill(
                    ctx,
                    @src(),
                    2,
                    if (stage.worktree) "worktree" else "inline",
                    tokens.canvas,
                    tokens.border_soft,
                    tokens.muted,
                );
            }

            try titan.spacer(ctx, @src(), .none);

            if (stage.on_ok.len > 0) {
                var ok_buf: [64]u8 = undefined;
                const ok_txt = std.mem.print(
                    &ok_buf,
                    "on ok → {s}",
                    .{stage.on_ok.get()},
                ) catch "on ok";
                try calm_pill(
                    ctx,
                    @src(),
                    3,
                    ok_txt,
                    tokens.badge_success_bg,
                    tokens.badge_success_border,
                    tokens.badge_success_fg,
                );
            }
            if (stage.on_fail.len > 0) {
                var fl_buf: [64]u8 = undefined;
                const fl_txt = std.mem.print(
                    &fl_buf,
                    "on fail → {s}",
                    .{stage.on_fail.get()},
                ) catch "on fail";
                try calm_pill(
                    ctx,
                    @src(),
                    4,
                    fl_txt,
                    tokens.badge_warn_bg,
                    tokens.badge_warn_border,
                    tokens.badge_warn_fg,
                );
            }
        }
    }

    if (hit.fired() and !mutated) {
        v.selected = index;
        v.stage_icon_state.open = false;
        ctx.refresh(@src());
    }
    return mutated;
}

/// Stage Inspector editing the selected stage's fields (id, kind, role, model, effort,
/// worktree toggle, task/question, transitions, and Reusable Icon Picker).
pub fn draw_stage_inspector(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const v = &studio.visual;
    const stage = v.selected_stage() orelse return;
    const read_only = studio.builder.read_only() or !v.lossless;
    var dirty = false;
    var insp_tree = elements.open(ctx);
    const insp = try insp_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_inspector").flex_col().w(.grow).p(.sm).gap(.sm)
        .rounded(.card).border_1()
        .fill_override(tokens.surface_2).border_rgba(tokens.border));
    defer insp.end(ctx);

    // Inspector header + tabs
    {
        var h_tree = elements.open(ctx);
        const h = try h_tree.begin_free(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().gap(.sm)
            .pb(.xs).border_1().border_sides(.{ .bottom = true }).border_rgba(tokens.border_soft));
        defer h.end(ctx);

        var title_buf: [72]u8 = undefined;
        const title = std.mem.print(
            &title_buf,
            "Inspector · {s}",
            .{stage.id.get()},
        ) catch "Inspector";
        _ = try titan.label(ctx, @src(), title, .{
            .role = .small,
            .ink_override = tokens.strong,
            .wrap = .none,
        });

        var tab_idx: u32 = @backingInt(v.inspector_tab);
        if (try titan.Segmented.new(&tab_idx, &INSP_LABELS)
            .tag("workflows_insp_tab")
            .accessible_label("Inspector tab")
            .show(ctx, @src()))
        {
            v.inspector_tab = @fromBackingInt(@as(u8, @intCast(tab_idx)));
            ctx.refresh(@src());
        }
        try titan.spacer(ctx, @src(), .none);
        if (read_only) {
            const ro_lbl = if (studio.builder.read_only())
                "Read-only (fork to edit)"
            else
                "Preview only (edit in .zon Code)";
            _ = try titan.label(ctx, @src(), ro_lbl, .{
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
        }
    }

    switch (v.inspector_tab) {
        .stage => {
            // Row 1: ID + Model override
            {
                var r1_tree = elements.open(ctx);
                const r1 = try r1_tree.begin_free(
                    ctx,
                    div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
                );
                defer r1.end(ctx);

                if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &stage.id, titan.TextField
                    .new(.none).tag("workflows_insp_id").label("Stage id")
                    .placeholder("stage_id").disabled(read_only)))
                {
                    dirty = true;
                }
                if (try edit_buf(ctx, @src(), vg.MODEL_BYTES_MAX, &stage.model, titan.TextField
                    .new(.none).tag("workflows_insp_model").label("Model")
                    .placeholder("Inherit default model").disabled(read_only)))
                {
                    dirty = true;
                }
            }

            // Row 2: Kind segmented
            if (!read_only) {
                var r2_tree = elements.open(ctx);
                const r2 = try r2_tree.begin_free(
                    ctx,
                    div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
                );
                defer r2.end(ctx);

                _ = try titan.label(ctx, @src(), "Kind", .{
                    .role = .small,
                    .ink_override = tokens.faint,
                    .wrap = .none,
                });
                var kind_idx: u32 = @backingInt(stage.kind);
                if (try titan.Segmented.new(&kind_idx, &KIND_LABELS)
                    .tag("workflows_insp_kind")
                    .accessible_label("Stage kind")
                    .show(ctx, @src()))
                {
                    stage.kind = @fromBackingInt(@as(u8, @intCast(kind_idx)));
                    dirty = true;
                }
            }

            // Row 3: Role select (for agent stages) or Policy segmented (for parallel stages)
            if (!read_only and stage.kind == .agent) {
                var r3_tree = elements.open(ctx);
                const r3 = try r3_tree.begin_free(
                    ctx,
                    div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
                );
                defer r3.end(ctx);

                _ = try titan.label(ctx, @src(), "Role", .{
                    .role = .small,
                    .ink_override = tokens.faint,
                    .wrap = .none,
                });
                var role_idx: u32 = @backingInt(stage.role);
                const role_res = try titan.components.Select.new(&role_idx, &ROLE_LABELS)
                    .tag("workflows_insp_role")
                    .show(ctx, @src());
                if (role_res.changed and role_idx < ROLE_LABELS.len) {
                    stage.role = @fromBackingInt(@as(u8, @intCast(role_idx)));
                    dirty = true;
                }
            } else if (!read_only and stage.kind == .parallel) {
                var r3_tree = elements.open(ctx);
                const r3 = try r3_tree.begin_free(
                    ctx,
                    div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
                );
                defer r3.end(ctx);

                _ = try titan.label(ctx, @src(), "Policy", .{
                    .role = .small,
                    .ink_override = tokens.faint,
                    .wrap = .none,
                });
                var pol_idx: u32 = @backingInt(stage.policy);
                if (try titan.Segmented.new(&pol_idx, &POLICY_LABELS)
                    .tag("workflows_insp_policy")
                    .accessible_label("Parallel policy")
                    .show(ctx, @src()))
                {
                    stage.policy = @fromBackingInt(@as(u8, @intCast(pol_idx)));
                    dirty = true;
                }
            }

            // Row 4: Effort + Worktree (agent stages only)
            if (!read_only and stage.kind == .agent) {
                var r4_tree = elements.open(ctx);
                const r4 = try r4_tree.begin_free(
                    ctx,
                    div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
                );
                defer r4.end(ctx);

                _ = try titan.label(ctx, @src(), "Effort", .{
                    .role = .small,
                    .ink_override = tokens.faint,
                    .wrap = .none,
                });
                var eff_idx: u32 = @backingInt(stage.effort);
                if (try titan.Segmented.new(&eff_idx, &EFFORT_LABELS)
                    .tag("workflows_insp_effort")
                    .accessible_label("Stage effort")
                    .show(ctx, @src()))
                {
                    stage.effort = @fromBackingInt(@as(u8, @intCast(eff_idx)));
                    stage.has_effort = true;
                    dirty = true;
                }

                if (try titan.Toggle.draw(ctx, @src(), "Worktree", &stage.worktree, .{
                    .tag = "workflows_insp_worktree",
                })) {
                    stage.has_worktree = true;
                    dirty = true;
                }
            }
            if (!read_only) {
                if (try icon_picker.draw(ctx, @src(), &stage.icon, &v.stage_icon_state, .{
                    .tag = "workflows_stage_icon",
                    .allow_inherit = true,
                    .inherit_label = "Inherit role icon",
                    .title = "Stage icon",
                    .compact = true,
                })) {
                    dirty = true;
                }
            }
        },
        .prompt => {
            switch (stage.kind) {
                .gate => {
                    if (try edit_buf(
                        ctx,
                        @src(),
                        vg.TEXT_BYTES_MAX,
                        &stage.question,
                        titan.TextField.new(.none).tag("workflows_insp_question")
                            .label("Gate question").placeholder("Approve merge?")
                            .disabled(read_only),
                    )) {
                        dirty = true;
                    }
                    if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &stage.approve, titan.TextField
                        .new(.none).tag("workflows_insp_approve").label("Approve option")
                        .placeholder("approve").disabled(read_only)))
                    {
                        dirty = true;
                    }
                },
                .check => {
                    if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &stage.of, titan.TextField
                        .new(.none).tag("workflows_insp_of").label("Target stage (.of)")
                        .placeholder("Optional prior stage id").disabled(read_only)))
                    {
                        dirty = true;
                    }
                },
                .workflow => {
                    if (try edit_buf(
                        ctx,
                        @src(),
                        vg.ID_BYTES_MAX,
                        &stage.workflow_ref,
                        titan.TextField.new(.none).tag("workflows_insp_workflow")
                            .label("Sub-workflow name (.workflow)")
                            .placeholder("zig_lane").disabled(read_only),
                    )) {
                        dirty = true;
                    }
                },
                .parallel => {
                    if (stage.branch_count > 0) {
                        if (try edit_buf(
                            ctx,
                            @src(),
                            vg.TEXT_BYTES_MAX,
                            &stage.branches[0].task,
                            titan.TextField.new(.none).tag("workflows_insp_task")
                                .label("Primary branch task")
                                .placeholder("Execute parallel task…").disabled(read_only),
                        )) {
                            dirty = true;
                        }
                    }
                },
                .agent => {
                    if (try edit_buf(ctx, @src(), vg.TEXT_BYTES_MAX, &stage.task, titan.TextField
                        .new(.none).tag("workflows_insp_task").label("Task prompt")
                        .placeholder("Prompt for agent stage…").disabled(read_only)))
                    {
                        dirty = true;
                    }
                    if (!read_only) {
                        var ph_tree = elements.open(ctx);
                        const ph = try ph_tree.begin_free(
                            ctx,
                            div().at(@src()).flex_row().items_center().gap(.xs),
                        );
                        defer ph.end(ctx);
                        _ = try titan.label(ctx, @src(), "Insert:", .{
                            .role = .small,
                            .ink_override = tokens.faint,
                        });
                        for ([_][]const u8{ "{task}", "{prev}", "{feedback}" }, 0..) |tok, idx| {
                            if (try titan.Button.draw(ctx, @src(), tok, .{
                                .key = .{ .number = idx },
                                .variant = .subtle,
                                .size = .compact,
                                .role = .small,
                            })) {
                                if (stage.task.len == 0) {
                                    stage.task.set(tok);
                                    dirty = true;
                                } else {
                                    var tmp: [vg.TEXT_BYTES_MAX]u8 = undefined;
                                    if (std.mem.print(
                                        &tmp,
                                        "{s} {s}",
                                        .{ stage.task.get(), tok },
                                    )) |joined| {
                                        stage.task.set(joined);
                                        dirty = true;
                                    } else |_| {}
                                }
                            }
                        }
                    }
                },
            }
        },
        .routing => {
            {
                var r_tree = elements.open(ctx);
                const r = try r_tree.begin_free(
                    ctx,
                    div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
                );
                defer r.end(ctx);

                if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &stage.on_ok, titan.TextField
                    .new(.none).tag("workflows_insp_on_ok").label("on_ok target")
                    .placeholder("done").disabled(read_only)))
                {
                    dirty = true;
                }
                if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &stage.on_fail, titan.TextField
                    .new(.none).tag("workflows_insp_on_fail").label("on_fail target")
                    .placeholder("block").disabled(read_only)))
                {
                    dirty = true;
                }
            }
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &v.entry, titan.TextField
                .new(.none).tag("workflows_insp_entry").label("Workflow entry stage")
                .placeholder("entry stage id").disabled(read_only)))
            {
                dirty = true;
            }
        },
    }

    if (dirty and !read_only) {
        studio.apply_visual_to_source(gpa) catch |err| switch (err) {
            error.OutOfMemory => studio.say(.danger, "Out of memory", .{}),
        };
        ctx.refresh(@src());
    }
}
