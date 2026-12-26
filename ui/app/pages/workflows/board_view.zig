//! Workbench v2 Workflows Studio panels: 220px `.zon` File Sidebar, `+ New Workflow` Creation Flow,
//! Top Builder Toolbar, Interactive Dot-Grid DAG Node-Graph Canvas (`graph_canvas`),
//! and 3-column Collapsible Stage Inspector Drawer.
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const icon_picker = @import("../settings/icon_picker.zig");
const page_tabs = @import("../settings/page_tabs.zig");
const Studio = @import("Studio.zig");
const vg = @import("visual_graph.zig");
const graph_canvas = @import("graph_canvas.zig");

const wire = ymir_client.wire;
const elements = titan.elements;
const div = elements.div;
const components = titan.components;
const Allocator = std.mem.Allocator;
const Context = titan.Context;
pub const Error = graph_canvas.Error;
const Icon = titan.command.Icon;

const SIDEBAR_WIDTH: f32 = 220;
const INSPECTOR_HEIGHT: f32 = 248;
const NAME_FIELD_WIDTH: f32 = 168;
const TAG_BYTES_MAX = 64;

const SPLIT_LABELS = [_][]const u8{ "Graph", "Split + .zon", ".zon Code" };
const INSP_LABELS = [_][]const u8{ "StageSpec", "Task & Prompt", "Routing & Callbacks", "External Tools" };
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

/// 220px left workflow `.zon` file browser rail matching Prototype Image #2.
pub fn draw_sidebar(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const width = ctx.metrics.px(SIDEBAR_WIDTH, 22);
    var rail_tree = elements.open(ctx);
    const rail = try rail_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_sidebar").flex_col()
        .w(.{ .fixed = width }).h(.grow).min_h(0)
        .border_1().border_sides(.{ .right = true })
        .fill_override(tokens.sidebar_bg).border_rgba(tokens.border_soft));
    defer rail.end(ctx);

    // Header: `Workflow .zon Files` + `[+ New .zon]`
    {
        var hdr_tree = elements.open(ctx);
        const hdr = try hdr_tree.begin_free(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().p(.sm).gap(.xs)
            .border_1().border_sides(.{ .bottom = true }).border_rgba(tokens.border_soft));
        defer hdr.end(ctx);

        {
            var ttl_tree = elements.open(ctx);
            const ttl = try ttl_tree.begin_free(ctx, div().at(@src())
                .flex_1().min_w(0).overflow_hidden());
            defer ttl.end(ctx);
            _ = try titan.label(ctx, @src(), "Workflow .zon Files", .{
                .role = .small,
                .ink_override = tokens.strong,
                .wrap = .none,
            });
        }

        if (try titan.Button.draw(ctx, @src(), "+ New .zon", .{
            .tag = "workflows_new_btn",
            .variant = .primary,
            .size = .compact,
            .role = .small,
        })) {
            studio.visual.open_create();
            ctx.refresh(@src());
        }
    }

    // Filter input
    {
        var sf_tree = elements.open(ctx);
        const sf = try sf_tree.begin_free(ctx, div().at(@src())
            .w(.grow).px(.sm).pt(.sm).pb(.xs));
        defer sf.end(ctx);
        _ = try edit_buf(ctx, @src(), 64, &studio.visual.sidebar_filter, titan.TextField
            .new(.none).tag("workflows_sidebar_search").label("Filter workflows")
            .placeholder("Filter .zon files…"));
    }

    // Grouped file list: PROJECT / GLOBAL / BUNDLED
    {
        var list_tree = elements.open(ctx);
        const list = try list_tree.begin_free(ctx, div().at(@src())
            .tag("workflows_sidebar_list").flex_col().w(.grow).h(.grow).min_h(0)
            .px(.sm).pb(.sm).gap(.xs).overflow_y_scroll());
        defer list.end(ctx);

        const q = std.mem.trim(u8, studio.visual.sidebar_filter.get(), " \t");
        const active_name = studio.builder.name.get();
        const active_tier = studio.builder.tier;

        _ = try titan.label(ctx, @src(), "PROJECT · .YMIR/WORKFLOWS/", .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });

        var proj_shown: usize = 0;
        for (studio.entries(), 0..) |*entry, idx| {
            if (entry.tier != .project) continue;
            if (q.len > 0 and std.ascii.findIgnoreCase(entry.name, q) == null) continue;
            proj_shown += 1;
            const is_active = studio.builder.loaded and entry.tier == active_tier and
                std.mem.eql(u8, entry.name, active_name);
            try draw_sidebar_item(studio, ctx, entry, idx, is_active);
        }
        // Unsaved project draft created from `+ New .zon`
        if (studio.builder.loaded and studio.builder.tier == .project and active_name.len > 0) {
            var exists = false;
            for (studio.entries()) |*entry| {
                if (entry.tier == .project and std.mem.eql(u8, entry.name, active_name)) {
                    exists = true;
                    break;
                }
            }
            if (!exists and (q.len == 0 or std.ascii.findIgnoreCase(active_name, q) != null)) {
                proj_shown += 1;
                try draw_draft_sidebar_item(ctx, active_name);
            }
        }
        if (proj_shown == 0) {
            _ = try titan.label(ctx, @src(), "No project .zon files", .{
                .role = .small,
                .ink_override = tokens.faint,
            });
        }

        _ = try titan.label(ctx, @src(), "GLOBAL · ~/.YMIR/WORKFLOWS/", .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });
        var global_shown: usize = 0;
        for (studio.entries(), 0..) |*entry, idx| {
            if (entry.tier != .user) continue;
            if (q.len > 0 and std.ascii.findIgnoreCase(entry.name, q) == null) continue;
            global_shown += 1;
            const is_active = studio.builder.loaded and entry.tier == active_tier and
                std.mem.eql(u8, entry.name, active_name);
            try draw_sidebar_item(studio, ctx, entry, idx, is_active);
        }
        if (global_shown == 0) {
            _ = try titan.label(ctx, @src(), "No global .zon files", .{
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

    // Bottom footer: `Duplicate` | `Delete`
    {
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
            .disabled = !studio.builder.loaded,
        })) {
            studio.duplicate_current(gpa) catch |err| switch (err) {
                error.OutOfMemory => studio.say(.danger, "Out of memory", .{}),
            };
            ctx.refresh(@src());
        }
        try titan.spacer(ctx, @src(), .none);
        if (try titan.Button.draw(ctx, @src(), "Delete", .{
            .tag = "workflows_sidebar_del",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
            .disabled = !studio.builder.loaded or studio.builder.read_only(),
        })) {
            studio.close_draft();
            ctx.refresh(@src());
        }
    }
}

fn draw_draft_sidebar_item(ctx: *Context, active_name: []const u8) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var draft_tree = elements.open(ctx);
    const d = try draft_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_sidebar_draft").flex_row().w(.grow).items_center()
        .px(.sm).py(.xs).gap(.xs).rounded(.field).border_1()
        .fill_override(tokens.selection).border_rgba(tokens.border_focus));
    defer d.end(ctx);

    var lbl_buf: [vg.ID_BYTES_MAX + 12]u8 = undefined;
    const lbl = std.mem.print(&lbl_buf, "◈ {s}.zon*", .{active_name}) catch active_name;
    _ = try titan.label(ctx, @src(), lbl, .{
        .role = .small,
        .ink_override = tokens.strong,
        .wrap = .none,
    });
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
    const border = if (active) tokens.border_focus else tokens.sidebar_bg;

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

        var name_buf: [vg.ID_BYTES_MAX + 10]u8 = undefined;
        const shown = std.mem.print(&name_buf, "◈ {s}.zon", .{entry.name}) catch entry.name;
        _ = try titan.label(ctx, @src(), shown, .{
            .role = .small,
            .ink_override = if (active or hit.hovered) tokens.strong else tokens.muted,
            .wrap = .none,
        });
        if (entry.parse_error != null) {
            try titan.spacer(ctx, @src(), .none);
            _ = try titan.label(ctx, @src(), "!", .{
                .role = .small,
                .ink_override = tokens.danger,
                .wrap = .none,
            });
        }
    }
    if (hit.fired()) {
        studio.visual.create_open = false;
        studio.request_open(entry.name, entry.tier);
        ctx.refresh(@src());
    }
}

/// Creation flow panel (`+ New .zon`): template picker, name, tier, description, icon picker.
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
            const tag = std.mem.print(&tbuf, "workflows_tpl_{s}", .{@tagName(tpl)}) catch "workflows_tpl";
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

    _ = try edit_buf(ctx, @src(), vg.TEXT_BYTES_MAX, &v.create_desc, titan.TextField
        .new(.none).tag("workflows_create_desc").label("Description")
        .placeholder("Short description of what this workflow runs"));

    _ = try icon_picker.draw(ctx, @src(), &v.create_icon, &v.create_icon_state, .{
        .tag = "workflows_create_icon",
        .allow_inherit = true,
        .inherit_label = "Default workflow icon",
        .title = "Workflow icon",
        .compact = true,
    });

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

/// Top Builder Toolbar matching Prototype Image #2:
/// filename field, `Graph | Split + .zon | .zon Code`, `+ Agent | + Check | + Gate | + Loop | Save .zon | ▶ Live Run`
/// plus Pop-to-tab / Close icons.
pub fn draw_builder_toolbar(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
    on_close: *const fn (*Studio, *Context) void,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const v = &studio.visual;
    const builder = &studio.builder;
    const read_only = builder.read_only() or !v.lossless;
    const name_w = ctx.metrics.px(NAME_FIELD_WIDTH, 18);

    var bar_tree = elements.open(ctx);
    const bar = try bar_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_board_toolbar").flex_row().w(.grow).items_center()
        .px(.sm).py(.xs).gap(.xs)
        .border_1().border_sides(.{ .bottom = true })
        .fill_override(tokens.surface_2).border_rgba(tokens.border_soft)
        .overflow_x_hidden());
    defer bar.end(ctx);

    // Filename field (`<name>.zon`)
    {
        var nf_tree = elements.open(ctx);
        const nf = try nf_tree.begin_free(ctx, div().at(@src()).w(.{ .fixed = name_w }));
        defer nf.end(ctx);
        var next = builder.name.bytes;
        var text_buf: titan.TextField.TextBuffer = .{ .bytes = &next, .len = builder.name.len };
        const edited = try titan.TextField.new(.none)
            .tag("workflows_name")
            .label("Workflow filename")
            .placeholder("workflow.zon")
            .value(&text_buf)
            .show(ctx, @src());
        if (edited.changed) {
            builder.name.bytes = next;
            builder.name.len = text_buf.len;
            builder.replace_tier = null;
            ctx.refresh(@src());
        }
    }

    // View mode switch: `Graph | Split + .zon | .zon Code`
    var split_idx: u32 = @backingInt(v.split_mode);
    if (try titan.Segmented.new(&split_idx, &SPLIT_LABELS)
        .tag("workflows_split_mode")
        .accessible_label("Builder view mode")
        .show(ctx, @src()))
    {
        v.split_mode = @fromBackingInt(@as(u8, @intCast(split_idx)));
        ctx.refresh(@src());
    }

    try titan.spacer(ctx, @src(), .none);

    // Stage add actions (`+ Agent`, `+ Check`, `+ Gate`, `+ Loop`)
    if (!read_only and builder.format == .zon) {
        const adds = [_]struct {
            kind: ?vg.StageKind,
            label: []const u8,
            tag: []const u8,
        }{
            .{ .kind = .agent, .label = "+ Agent", .tag = "workflows_add_agent" },
            .{ .kind = .check, .label = "+ Check", .tag = "workflows_add_check" },
            .{ .kind = .gate, .label = "+ Gate", .tag = "workflows_add_gate" },
            .{ .kind = null, .label = "+ Loop", .tag = "workflows_add_loop" },
        };
        for (adds, 0..) |item, idx| {
            if (try titan.Button.draw(ctx, @src(), item.label, .{
                .key = .{ .number = idx },
                .tag = item.tag,
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                const ok = if (item.kind) |k| v.add_stage(k) else v.add_loop_stage();
                if (ok) {
                    studio.apply_visual_to_source(gpa) catch |err| switch (err) {
                        error.OutOfMemory => studio.say(.danger, "Out of memory", .{}),
                    };
                    ctx.refresh(@src());
                }
            }
        }
    }

    // Save / Fork button(s)
    if (builder.loaded) {
        const save_busy = studio.busy(.save) or studio.busy(.open);
        if (builder.read_only()) {
            if (try titan.Button.draw(ctx, @src(), "Fork to Project", .{
                .tag = "workflows_save_project",
                .variant = .primary,
                .size = .compact,
                .role = .small,
                .disabled = save_busy,
            })) {
                studio.request_save(.project);
                ctx.refresh(@src());
            }
            if (try titan.Button.draw(ctx, @src(), "Fork to User", .{
                .tag = "workflows_save_user",
                .variant = .secondary,
                .size = .compact,
                .role = .small,
                .disabled = save_busy,
            })) {
                studio.request_save(.user);
                ctx.refresh(@src());
            }
        } else {
            const save_lbl = if (builder.dirty()) "Save .zon *" else "Save .zon";
            if (try titan.Button.draw(ctx, @src(), save_lbl, .{
                .tag = "workflows_save_project",
                .variant = .secondary,
                .size = .compact,
                .role = .small,
                .disabled = save_busy,
            })) {
                studio.request_save(if (builder.tier == .user) .user else .project);
                ctx.refresh(@src());
            }
        }
    }

    // `▶ Live Run` button
    if (try titan.Button.draw(ctx, @src(), "▶ Live Run", .{
        .tag = "workflows_live_run",
        .variant = .primary,
        .size = .compact,
        .role = .small,
    })) {
        studio.select_tab(.runs);
        ctx.refresh(@src());
    }

    try page_tabs.pop_button(ctx, &studio.popped, "workflows_pop_out");
    if (!studio.popped and try titan.IconButton.button(ctx, @src(), .close, .{
        .tag = "workflows_close",
        .tooltip_text = "Close (Esc)",
        .accessible_label = "Close",
    })) {
        on_close(studio, ctx);
    }
}

/// Compact validation banner & notice strip above the canvas.
pub fn draw_validation_banner(studio: *Studio, ctx: *Context) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const v = &studio.visual;
    var diags: [vg.DIAG_MAX]vg.Diag = undefined;
    const count = v.validate(&diags).len;

    const locked = !v.lossless and studio.builder.loaded and !studio.builder.read_only();
    const notice = studio.notice.text.get();
    if (!locked and count == 0 and notice.len == 0 and !studio.builder.loaded) return;

    var ban_tree = elements.open(ctx);
    const ban = try ban_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_validation_banner").flex_col().w(.grow)
        .px(.sm).py(.xs).gap(.xs)
        .border_1().border_sides(.{ .bottom = true })
        .fill_override(if (count > 0) tokens.danger_soft else tokens.surface)
        .border_rgba(if (count > 0) tokens.danger else tokens.border_soft));
    defer ban.end(ctx);

    if (locked) {
        _ = try titan.label(ctx, @src(), "Visual preview locked — edit .zon directly to preserve advanced fields", .{
            .tag = "workflows_visual_locked",
            .role = .small,
            .ink_override = tokens.warning,
            .wrap = .none,
        });
    } else if (count == 0) {
        var ok_buf: [64]u8 = undefined;
        const ok_txt = std.mem.print(&ok_buf, "Graph valid · {d} stages · lossless .zon", .{v.stage_count}) catch "Graph valid";
        _ = try titan.label(ctx, @src(), ok_txt, .{
            .role = .small,
            .ink_override = tokens.success,
            .wrap = .none,
        });
    } else {
        var err_buf: [160]u8 = undefined;
        const msg = std.mem.print(&err_buf, "{d} issue(s): {s}", .{ count, diags[0].message.get() }) catch diags[0].message.get();
        _ = try titan.label(ctx, @src(), msg, .{
            .role = .small,
            .ink_override = tokens.danger,
            .wrap = .none,
        });
    }

    if (notice.len > 0) {
        try components.CutLabel.show(ctx, @src(), notice, .{
            .tag = "workflows_notice",
            .role = .small,
            .color = studio.notice.color,
        });
    }
}

/// Interactive dot-grid pan/zoom DAG node-graph canvas for Workflow Builder.
pub fn draw_visual_board(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
) Error!void {
    const v = &studio.visual;
    const read_only = studio.builder.read_only() or !v.lossless;

    // Build GraphData from VisualGraph (using stack-local string buffers for formatted labels).
    var gdata: graph_canvas.GraphData = .{};
    var title_bufs: [graph_canvas.NODES_MAX][64]u8 = undefined;
    var badge_bufs: [graph_canvas.NODES_MAX][32]u8 = undefined;
    var skill_bufs: [graph_canvas.NODES_MAX][48]u8 = undefined;
    var chip1_bufs: [graph_canvas.NODES_MAX][40]u8 = undefined;
    var chip2_bufs: [graph_canvas.NODES_MAX][40]u8 = undefined;
    var status_bufs: [graph_canvas.NODES_MAX][24]u8 = undefined;
    var group_bufs: [graph_canvas.GROUPS_MAX][48]u8 = undefined;

    const wf_name = if (studio.builder.name.len > 0) studio.builder.name.get() else "workflow";
    const root_title = std.mem.print(&title_bufs[0], "{s}.zon", .{wf_name}) catch wf_name;
    const rev_badge = std.mem.print(&status_bufs[0], "max_rev {d}", .{v.max_revisions}) catch "max_rev";
    var root_chip1: []const u8 = "";
    var root_chip2: []const u8 = "";
    if (v.input_count > 0) {
        root_chip1 = std.mem.print(&chip1_bufs[0], "{s}{s}", .{
            v.inputs[0].name.get(),
            if (v.inputs[0].required) " (req)" else "",
        }) catch v.inputs[0].name.get();
    }
    if (v.input_count > 1) {
        root_chip2 = std.mem.print(&chip2_bufs[0], "{s}{s}", .{
            v.inputs[1].name.get(),
            if (v.inputs[1].required) " (req)" else "",
        }) catch v.inputs[1].name.get();
    }

    _ = gdata.push_node(.{
        .id = "__spec__",
        .title = root_title,
        .subtitle = if (v.description.len > 0) v.description.get() else "WorkflowSpec root",
        .kind = .defaults,
        .kind_badge = "WorkflowSpec",
        .status = .idle,
        .status_badge = rev_badge,
        .model = "agent_defaults",
        .worktree_tag = "worktree",
        .skills_label = if (v.tag_count > 0) v.tags[0].get() else "no tags",
        .effort_tag = ".high",
        .chip1 = root_chip1,
        .chip2 = root_chip2,
        .footer_left = if (studio.builder.tier == .bundled) "bundled" else "project",
        .footer_right = "local",
        .stage_idx = null,
        .x = v.root_x,
        .y = v.root_y,
        .has_pos = v.root_has_pos,
    });

    // Map each VisualStage index -> primary canvas node index (and last node index for parallel fanout).
    var stage_first_node: [vg.STAGES_MAX]?u16 = @splat(null);
    var stage_last_node: [vg.STAGES_MAX]?u16 = @splat(null);

    for (v.slice(), 0..) |*st, si| {
        if (st.kind == .parallel and st.branch_count > 0) {
            var grp: graph_canvas.Group = .{
                .kind = .parallel,
                .label = if (gdata.group_count < graph_canvas.GROUPS_MAX)
                    (std.mem.print(&group_bufs[gdata.group_count], "parallel · {s} ({s})", .{
                        st.id.get(),
                        st.policy.label(),
                    }) catch st.id.get())
                else
                    st.id.get(),
            };
            for (st.branches_slice(), 0..) |*br, bi| {
                const nid = gdata.node_count;
                if (nid >= graph_canvas.NODES_MAX) break;
                const kb = std.mem.print(&badge_bufs[nid], ".agent · .{s}", .{br.role.label()}) catch ".agent";
                const c1 = std.mem.print(&chip1_bufs[nid], "ok → {s}", .{st.on_ok.get()}) catch "ok → done";
                const eff = if (br.effort) |e|
                    (std.mem.print(&status_bufs[nid], ".{s}", .{e.label()}) catch ".high")
                else
                    ".high";
                const pushed = gdata.push_node(.{
                    .id = br.id.get(),
                    .title = br.id.get(),
                    .subtitle = if (br.task.len > 0) br.task.get() else "Parallel worker branch",
                    .kind = .agent,
                    .kind_badge = kb,
                    .status = .idle,
                    .status_badge = "",
                    .model = if (br.model.len > 0) br.model.get() else "default",
                    .worktree_tag = if (br.worktree orelse true) "worktree" else "inline",
                    .skills_label = "inherited",
                    .effort_tag = eff,
                    .chip1 = c1,
                    .footer_left = st.id.get(),
                    .footer_right = "parallel",
                    .stage_idx = si,
                    .branch_idx = bi,
                    .x = br.pos_x,
                    .y = br.pos_y,
                    .has_pos = br.has_pos,
                }) orelse break;
                if (stage_first_node[si] == null) stage_first_node[si] = pushed;
                stage_last_node[si] = pushed;
                grp.push_member(pushed);
            }
            if (grp.member_count > 0 and gdata.group_count < graph_canvas.GROUPS_MAX) {
                gdata.push_group(grp);
            }
            continue;
        }

        const nid = gdata.node_count;
        if (nid >= graph_canvas.NODES_MAX) break;
        const kind_badge = switch (st.kind) {
            .agent => std.mem.print(&badge_bufs[nid], ".agent · .{s}", .{st.role.label()}) catch ".agent",
            .check => ".check",
            .gate => ".gate",
            .parallel => ".parallel",
            .workflow => ".workflow",
        };
        const sub = switch (st.kind) {
            .agent => if (st.task.len > 0) st.task.get() else "Agent stage",
            .check => if (st.of.len > 0) st.of.get() else "Verification check",
            .gate => if (st.question.len > 0) st.question.get() else "Approval gate",
            .parallel => "Parallel fanout",
            .workflow => if (st.workflow_ref.len > 0) st.workflow_ref.get() else "Sub-workflow",
        };
        const sk_lbl = if (st.skill_count == 0)
            "no skills"
        else if (st.skill_count == 1)
            st.skills[0].get()
        else
            (std.mem.print(&skill_bufs[nid], "{s} +{d}", .{ st.skills[0].get(), st.skill_count - 1 }) catch st.skills[0].get());
        const eff_lbl = std.mem.print(&status_bufs[nid], ".{s}", .{st.effort.label()}) catch ".high";
        const c1 = std.mem.print(&chip1_bufs[nid], "ok → {s}", .{
            if (st.on_ok.len > 0) st.on_ok.get() else "done",
        }) catch "ok → done";
        const fail_txt = st.on_fail.get();
        const is_rework = fail_txt.len > 0 and !std.mem.eql(u8, fail_txt, "block") and !std.mem.eql(u8, fail_txt, "done");
        const c2 = if (is_rework)
            (std.mem.print(&chip2_bufs[nid], "↺ {s}", .{fail_txt}) catch "")
        else
            "";

        const pushed = gdata.push_node(.{
            .id = st.id.get(),
            .title = st.id.get(),
            .subtitle = sub,
            .kind = switch (st.kind) {
                .agent => .agent,
                .check => .check,
                .gate => .gate,
                .parallel => .parallel,
                .workflow => .workflow,
            },
            .kind_badge = kind_badge,
            .status = .idle,
            .status_badge = if (st.kind == .gate) "⏸ gate" else "",
            .model = if (st.model.len > 0) st.model.get() else "default",
            .worktree_tag = if (st.worktree) "worktree" else "inline",
            .skills_label = sk_lbl,
            .effort_tag = eff_lbl,
            .chip1 = c1,
            .chip2 = c2,
            .chip2_is_rework = is_rework,
            .footer_left = if (st.command_count > 0) st.commands[0].get() else st.kind.label(),
            .footer_right = if (st.worktree) "worktree" else "inline",
            .stage_idx = si,
            .x = st.pos_x,
            .y = st.pos_y,
            .has_pos = st.has_pos,
        }) orelse break;

        stage_first_node[si] = pushed;
        stage_last_node[si] = pushed;

        // Attach external tool satellites for this stage
        for (st.externals[0..st.external_count]) |*ex| {
            gdata.push_satellite(.{
                .node_idx = pushed,
                .kind = ex.kind,
                .label = ex.label.get(),
                .target = ex.target.get(),
            });
        }
    }

    // Wire root WorkflowSpec -> entry stage (or first stage).
    const entry_si = find_stage_index(v, v.entry.get()) orelse if (v.stage_count > 0) @as(usize, 0) else null;
    if (entry_si) |esi| {
        if (stage_first_node[esi]) |first_n| {
            const last_n = stage_last_node[esi] orelse first_n;
            var nid = first_n;
            while (nid <= last_n) : (nid += 1) {
                gdata.push_edge(.{ .from = 0, .to = nid, .kind = .forward, .label = "base + task" });
            }
        }
    }

    // Wire stage -> on_ok (forward) and stage -> on_fail (loop-back rework arch + amber loop box).
    for (v.slice(), 0..) |*st, si| {
        const src_first = stage_first_node[si] orelse continue;
        const src_last = stage_last_node[si] orelse src_first;

        if (find_stage_index(v, st.on_ok.get())) |ok_si| {
            if (stage_first_node[ok_si]) |dst_first| {
                const dst_last = stage_last_node[ok_si] orelse dst_first;
                var sn = src_first;
                while (sn <= src_last) : (sn += 1) {
                    var dn = dst_first;
                    while (dn <= dst_last) : (dn += 1) {
                        gdata.push_edge(.{
                            .from = sn,
                            .to = dn,
                            .kind = .forward,
                            .label = if (st.kind == .check) "passed" else "ok",
                        });
                    }
                }
            }
        }

        if (find_stage_index(v, st.on_fail.get())) |fail_si| {
            if (stage_first_node[fail_si]) |dst_first| {
                const is_loop = fail_si <= si;
                gdata.push_edge(.{
                    .from = src_first,
                    .to = dst_first,
                    .kind = if (is_loop) .loop else .forward,
                    .label = if (is_loop) "on_fail · rework" else "on_fail",
                });
                if (is_loop and gdata.group_count < graph_canvas.GROUPS_MAX) {
                    var lg: graph_canvas.Group = .{
                        .kind = .loop,
                        .label = std.mem.print(&group_bufs[gdata.group_count], "loop · {s} (max {d})", .{
                            st.id.get(),
                            v.max_revisions,
                        }) catch "loop · rework",
                    };
                    var k = fail_si;
                    while (k <= si) : (k += 1) {
                        if (stage_first_node[k]) |mn_first| {
                            const mn_last = stage_last_node[k] orelse mn_first;
                            var mn = mn_first;
                            while (mn <= mn_last) : (mn += 1) {
                                lg.push_member(mn);
                            }
                        }
                    }
                    gdata.push_group(lg);
                }
            }
        }
    }

    // Sync selected node index
    gdata.selected_node = if (v.root_selected or v.stage_count == 0)
        0
    else
        stage_first_node[@min(v.selected, v.stage_count - 1)] orelse 0;

    // Draw interactive dot-grid pan/zoom DAG canvas
    const act = try graph_canvas.draw(ctx, &gdata, &v.camera, .{
        .mode = .builder,
        .tag_prefix = "workflows",
        .show_hud = true,
        .allow_drag_nodes = !read_only,
    });
    v.sync_camera_fields();

    switch (act) {
        .none => {},
        .select_node => |nid| {
            if (nid < gdata.node_count) {
                if (gdata.nodes[nid].stage_idx) |si| {
                    v.root_selected = false;
                    v.selected = si;
                } else {
                    v.root_selected = true;
                }
                ctx.refresh(@src());
            }
        },
        .move_node => |mv| {
            if (mv.node_idx < gdata.node_count) {
                const node = gdata.nodes[mv.node_idx];
                if (node.stage_idx) |si| {
                    if (node.branch_idx) |bi| {
                        if (bi < v.stages[si].branch_count) {
                            v.stages[si].branches[bi].pos_x = mv.x;
                            v.stages[si].branches[bi].pos_y = mv.y;
                            v.stages[si].branches[bi].has_pos = true;
                        }
                    } else {
                        v.stages[si].pos_x = mv.x;
                        v.stages[si].pos_y = mv.y;
                        v.stages[si].has_pos = true;
                    }
                } else {
                    v.root_x = mv.x;
                    v.root_y = mv.y;
                    v.root_has_pos = true;
                }
            }
        },
        .open_stage_chat, .camera_changed, .toggle_detail_collapsed => {},
    }
    _ = gpa;
}

fn find_stage_index(v: *const vg.VisualGraph, id: []const u8) ?usize {
    if (id.len == 0) return null;
    for (v.slice(), 0..) |*st, i| {
        if (std.mem.eql(u8, st.id.get(), id)) return i;
    }
    return null;
}

/// Bottom Collapsible Stage Inspector Drawer matching Prototype Image #2:
/// Tabs: `StageSpec | Task & Prompt | Routing & Callbacks | External Tools`.
pub fn draw_stage_inspector(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const v = &studio.visual;
    if (v.camera.detail_collapsed) return;

    const read_only = studio.builder.read_only() or !v.lossless;
    var is_root = v.root_selected or v.stage_count == 0;
    var st = if (!is_root) v.selected_stage() else null;
    const insp_h = ctx.metrics.px(INSPECTOR_HEIGHT, 12);

    var panel_tree = elements.open(ctx);
    const panel = try panel_tree.begin_free(ctx, div().at(@src())
        .tag("workflows_inspector").flex_col().w(.grow)
        .h(.{ .fixed = insp_h }).min_h(0)
        .rounded(.field).border_1()
        .fill_override(tokens.surface).border_rgba(tokens.border_soft)
        .overflow_hidden());
    defer panel.end(ctx);

    var mutated = false;

    // Inspector header bar
    {
        var hdr_tree = elements.open(ctx);
        const hdr = try hdr_tree.begin_free(ctx, div().at(@src())
            .flex_row().w(.grow).items_center().px(.sm).py(.xs).gap(.sm)
            .border_1().border_sides(.{ .bottom = true })
            .fill_override(tokens.surface_2).border_rgba(tokens.border_soft)
            .overflow_x_hidden());
        defer hdr.end(ctx);

        var kind_buf: [32]u8 = undefined;
        const kind_txt = if (st) |s| switch (s.kind) {
            .agent => std.mem.print(&kind_buf, ".agent · .{s}", .{s.role.label()}) catch ".agent",
            else => std.mem.print(&kind_buf, ".{s}", .{s.kind.label()}) catch ".stage",
        } else "WorkflowSpec";

        try titan.Badge.draw(ctx, @src(), kind_txt, .{
            .tone = if (st == null) .neutral else .accent,
        });

        const title_txt = if (st) |s| s.id.get() else studio.builder.name.get();
        _ = try titan.label(ctx, @src(), if (title_txt.len > 0) title_txt else "workflow", .{
            .role = .small,
            .ink_override = tokens.strong,
            .wrap = .none,
        });

        var tab_idx: u32 = @backingInt(v.inspector_tab);
        if (try titan.Segmented.new(&tab_idx, &INSP_LABELS)
            .tag("workflows_inspector_tab")
            .accessible_label("Inspector tab")
            .show(ctx, @src()))
        {
            v.inspector_tab = @fromBackingInt(@as(u8, @intCast(tab_idx)));
            ctx.refresh(@src());
        }

        try titan.spacer(ctx, @src(), .none);

        if (!read_only and st != null and v.stage_count > 1) {
            if (try titan.Button.draw(ctx, @src(), "Delete Stage", .{
                .tag = "workflows_stage_delete",
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                if (v.delete_stage(v.selected)) {
                    mutated = true;
                    is_root = v.root_selected or v.stage_count == 0;
                    st = if (!is_root) v.selected_stage() else null;
                }
            }
        }
        if (try titan.Button.draw(ctx, @src(), "⌄", .{
            .tag = "workflows_inspector_collapse",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            v.camera.detail_collapsed = true;
            ctx.refresh(@src());
        }
    }

    // Inspector body
    {
        var body_tree = elements.open(ctx);
        const body = try body_tree.begin_free(ctx, div().at(@src())
            .flex_col().w(.grow).h(.grow).min_w(0).min_h(0)
            .p(.sm).gap(.sm).overflow_y_scroll());
        defer body.end(ctx);

        if (is_root or st == null) {
            if (try draw_root_inspector(v, ctx, read_only, tokens)) mutated = true;
        } else {
            const s = st.?;
            const body_mutated = switch (v.inspector_tab) {
                .stage => try draw_stage_spec_tab(v, s, ctx, read_only, tokens),
                .prompt => try draw_prompt_tab(s, ctx, read_only, tokens),
                .routing => try draw_routing_tab(v, s, ctx, read_only, tokens),
                .externals => try draw_externals_tab(v, s, ctx, read_only, tokens),
            };
            if (body_mutated) mutated = true;
        }
    }

    if (mutated and !read_only) {
        studio.apply_visual_to_source(gpa) catch |err| switch (err) {
            error.OutOfMemory => studio.say(.danger, "Out of memory", .{}),
        };
        ctx.refresh(@src());
    }
}

fn draw_root_inspector(
    v: *vg.VisualGraph,
    ctx: *Context,
    read_only: bool,
    tokens: titan.themes.SemanticTokens,
) Error!bool {
    var mutated = false;
    var row_tree = elements.open(ctx);
    const grid = try row_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).min_w(0).gap(.md));
    defer grid.end(ctx);

    {
        var c1_tree = elements.open(ctx);
        const c1 = try c1_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).min_w(0).gap(.xs));
        defer c1.end(ctx);
        _ = try titan.label(ctx, @src(), "WORKFLOWSPEC DESCRIPTION & ENTRY", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        if (!read_only) {
            if (try edit_buf(ctx, @src(), vg.TEXT_BYTES_MAX, &v.description, titan.TextField
                .new(.none).tag("workflows_spec_desc").label("Description").placeholder("Workflow description")))
                mutated = true;
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &v.entry, titan.TextField
                .new(.none).tag("workflows_spec_entry").label("Entry stage").placeholder("plan")))
                mutated = true;
        } else {
            _ = try titan.label(ctx, @src(), v.description.get(), .{ .role = .small, .ink_override = tokens.text });
        }
    }
    {
        var c2_tree = elements.open(ctx);
        const c2 = try c2_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).min_w(0).gap(.xs));
        defer c2.end(ctx);
        _ = try titan.label(ctx, @src(), "WORKFLOWSPEC.WHEN & ICON", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        if (!read_only) {
            if (try edit_buf(ctx, @src(), vg.TEXT_BYTES_MAX, &v.when, titan.TextField
                .new(.none).tag("workflows_spec_when").label("When trigger").placeholder("When should the model use this?")))
                mutated = true;
            if (try icon_picker.draw(ctx, @src(), &v.workflow_icon, &v.wf_icon_state, .{
                .tag = "workflows_spec_icon",
                .allow_inherit = true,
                .inherit_label = "Default workflow icon",
                .title = "Workflow icon",
                .compact = true,
            })) mutated = true;
        } else {
            _ = try titan.label(ctx, @src(), v.when.get(), .{ .role = .small, .ink_override = tokens.muted });
        }
    }
    return mutated;
}

/// Exact 3-column `StageSpec` tab matching Prototype Image #2:
/// 1. `STAGESPEC IDENTITY & ROLE`
/// 2. `EXECUTION & ROUTING OVERRIDES`
/// 3. `STAGESPEC.SKILLS & COMMANDS`
fn draw_stage_spec_tab(
    v: *vg.VisualGraph,
    st: *vg.VisualStage,
    ctx: *Context,
    read_only: bool,
    tokens: titan.themes.SemanticTokens,
) Error!bool {
    var mutated = false;
    var row_tree = elements.open(ctx);
    const grid = try row_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).min_w(0).gap(.md));
    defer grid.end(ctx);

    // Column 1: STAGESPEC IDENTITY & ROLE
    {
        var c1_tree = elements.open(ctx);
        const c1 = try c1_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).min_w(0).gap(.xs));
        defer c1.end(ctx);

        _ = try titan.label(ctx, @src(), "STAGESPEC IDENTITY & ROLE", .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });

        if (!read_only) {
            var r1_tree = elements.open(ctx);
            const r1 = try r1_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).min_w(0).gap(.xs));
            defer r1.end(ctx);
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &st.id, titan.TextField
                .new(.none).tag("workflows_insp_id").label("Stage id").placeholder("stage_id")))
                mutated = true;
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &st.of, titan.TextField
                .new(.none).tag("workflows_insp_of").label(".of").placeholder(".of = null")))
                mutated = true;
        } else {
            _ = try titan.label(ctx, @src(), st.id.get(), .{ .role = .small, .ink_override = tokens.strong });
        }

        if (!read_only) {
            var r_tree = elements.open(ctx);
            const r = try r_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).items_center().gap(.xs));
            defer r.end(ctx);
            var cur_kind = @backingInt(st.kind);
            var k_buf: [20]u8 = undefined;
            const k_lbl = std.mem.print(&k_buf, ".{s}", .{KIND_LABELS[cur_kind]}) catch KIND_LABELS[cur_kind];
            if (try titan.Button.draw(ctx, @src(), k_lbl, .{
                .tag = "workflows_insp_kind",
                .variant = .secondary,
                .size = .compact,
                .role = .small,
            })) {
                cur_kind = (cur_kind + 1) % @as(u8, @intCast(KIND_LABELS.len));
                st.kind = @fromBackingInt(cur_kind);
                mutated = true;
            }
            if (st.kind == .agent) {
                var cur_role = @backingInt(st.role);
                var rl_buf: [20]u8 = undefined;
                const rl_lbl = std.mem.print(&rl_buf, ".{s}", .{ROLE_LABELS[cur_role]}) catch ROLE_LABELS[cur_role];
                if (try titan.Button.draw(ctx, @src(), rl_lbl, .{
                    .tag = "workflows_insp_role_cycle",
                    .variant = .secondary,
                    .size = .compact,
                    .role = .small,
                })) {
                    cur_role = (cur_role + 1) % @as(u8, @intCast(ROLE_LABELS.len));
                    st.role = @fromBackingInt(cur_role);
                    mutated = true;
                }
            }
        }

        if (!read_only) {
            if (try icon_picker.draw(ctx, @src(), &st.icon, &v.stage_icon_state, .{
                .tag = "workflows_insp_icon",
                .allow_inherit = true,
                .inherit_label = "Inherit role icon",
                .title = "Agent / Stage icon",
                .compact = true,
            })) mutated = true;
        }
    }

    // Column 2: EXECUTION & ROUTING OVERRIDES
    {
        var c2_tree = elements.open(ctx);
        const c2 = try c2_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).min_w(0).gap(.xs));
        defer c2.end(ctx);

        _ = try titan.label(ctx, @src(), "EXECUTION & ROUTING OVERRIDES", .{
            .role = .small,
            .ink_override = tokens.faint,
            .wrap = .none,
        });

        if (!read_only) {
            if (try edit_buf(ctx, @src(), vg.MODEL_BYTES_MAX, &st.model, titan.TextField
                .new(.none).tag("workflows_insp_model").label("Model").placeholder("inherit agent_defaults")))
                mutated = true;

            var eff_row_tree = elements.open(ctx);
            const eff_row = try eff_row_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).items_center().gap(.xs));
            defer eff_row.end(ctx);
            var cur_eff = @backingInt(st.effort);
            var ef_buf: [16]u8 = undefined;
            const ef_lbl = std.mem.print(&ef_buf, ".{s}", .{EFFORT_LABELS[cur_eff]}) catch EFFORT_LABELS[cur_eff];
            if (try titan.Button.draw(ctx, @src(), ef_lbl, .{
                .tag = "workflows_insp_effort",
                .variant = .secondary,
                .size = .compact,
                .role = .small,
            })) {
                cur_eff = (cur_eff + 1) % @as(u8, @intCast(EFFORT_LABELS.len));
                st.effort = @fromBackingInt(cur_eff);
                st.has_effort = true;
                mutated = true;
            }
            const wt_lbl = if (st.worktree) "worktree" else "inline";
            if (try titan.Button.draw(ctx, @src(), wt_lbl, .{
                .tag = "workflows_insp_worktree",
                .variant = if (st.worktree) .secondary else .subtle,
                .size = .compact,
                .role = .small,
            })) {
                st.worktree = !st.worktree;
                st.has_worktree = true;
                mutated = true;
            }
        }

        if (!read_only) {
            var rt_tree = elements.open(ctx);
            const rt = try rt_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).min_w(0).gap(.xs));
            defer rt.end(ctx);
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &st.on_ok, titan.TextField
                .new(.none).tag("workflows_insp_on_ok").label("on_ok →").placeholder("done")))
                mutated = true;
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &st.on_fail, titan.TextField
                .new(.none).tag("workflows_insp_on_fail").label("on_fail →").placeholder("block")))
                mutated = true;
        }
    }

    // Column 3: STAGESPEC.SKILLS & COMMANDS
    {
        var c3_tree = elements.open(ctx);
        const c3 = try c3_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).min_w(0).gap(.xs));
        defer c3.end(ctx);

        if (st.kind != .agent) {
            _ = try titan.label(ctx, @src(), "STAGESPEC.SKILLS & COMMANDS", .{
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
            _ = try titan.label(ctx, @src(), "Agent stages only", .{
                .role = .small,
                .ink_override = tokens.faint,
            });
        } else {
            var sk_hdr_buf: [64]u8 = undefined;
            const sk_hdr = std.mem.print(&sk_hdr_buf, "STAGESPEC.SKILLS ({d}) & COMMANDS ({d})", .{
                st.skill_count,
                st.command_count,
            }) catch "STAGESPEC.SKILLS & COMMANDS";
            _ = try titan.label(ctx, @src(), sk_hdr, .{
                .role = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });

            // Chips list
            {
                var chips_tree = elements.open(ctx);
                const chips = try chips_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).items_center().gap(.xs).overflow_x_hidden());
                defer chips.end(ctx);

                for (st.skills[0..st.skill_count], 0..) |*sk, si| {
                    var sb: [60]u8 = undefined;
                    const sl = std.mem.print(&sb, "⚡ {s} ×", .{sk.get()}) catch sk.get();
                    if (try titan.Button.draw(ctx, @src(), sl, .{
                        .key = .{ .number = si },
                        .variant = .secondary,
                        .size = .compact,
                        .role = .small,
                        .disabled = read_only,
                    })) {
                        if (st.remove_skill(si)) mutated = true;
                        break;
                    }
                }
                for (st.commands[0..st.command_count], 0..) |*cm, ci| {
                    var cb: [72]u8 = undefined;
                    const cl = std.mem.print(&cb, "$ {s} ×", .{cm.get()}) catch cm.get();
                    if (try titan.Button.draw(ctx, @src(), cl, .{
                        .key = .{ .number = ci + 16 },
                        .variant = .subtle,
                        .size = .compact,
                        .role = .small,
                        .disabled = read_only,
                    })) {
                        if (st.remove_command(ci)) mutated = true;
                        break;
                    }
                }
                if (st.skill_count == 0 and st.command_count == 0) {
                    _ = try titan.label(ctx, @src(), "Inherits agent_defaults", .{
                        .role = .small,
                        .ink_override = tokens.faint,
                    });
                }
            }

            if (!read_only) {
                _ = try edit_buf(ctx, @src(), 64, &v.skill_input, titan.TextField
                    .new(.none).tag("workflows_insp_skill_input").label("Skill or command")
                    .placeholder("skill or command…"));
                var add_tree = elements.open(ctx);
                const add_row = try add_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).items_center().gap(.xs));
                defer add_row.end(ctx);
                if (try titan.Button.draw(ctx, @src(), "+ Skill", .{
                    .tag = "workflows_insp_add_skill",
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                })) {
                    if (st.add_skill(v.skill_input.get())) {
                        v.skill_input = .{};
                        mutated = true;
                    }
                }
                if (try titan.Button.draw(ctx, @src(), "+ Cmd", .{
                    .tag = "workflows_insp_add_cmd",
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                })) {
                    if (st.add_command(v.skill_input.get())) {
                        v.skill_input = .{};
                        mutated = true;
                    }
                }
            }
        }
    }

    return mutated;
}

fn draw_prompt_tab(
    st: *vg.VisualStage,
    ctx: *Context,
    read_only: bool,
    tokens: titan.themes.SemanticTokens,
) Error!bool {
    var mutated = false;
    if (st.kind == .gate) {
        _ = try titan.label(ctx, @src(), "STAGESPEC.QUESTION & APPROVE OPTION", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        if (!read_only) {
            if (try edit_buf(ctx, @src(), vg.TEXT_BYTES_MAX, &st.question, titan.TextField
                .new(.none).tag("workflows_insp_question").label("Gate question").placeholder("Approve stage outcome?")))
                mutated = true;
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &st.approve, titan.TextField
                .new(.none).tag("workflows_insp_approve").label("Approve option").placeholder("approve")))
                mutated = true;
        }
    } else if (st.kind == .workflow) {
        _ = try titan.label(ctx, @src(), "CHILD WORKFLOW REFERENCE", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        if (!read_only) {
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &st.workflow_ref, titan.TextField
                .new(.none).tag("workflows_insp_wf_ref").label("Workflow name").placeholder("zig_lane")))
                mutated = true;
        }
    } else {
        _ = try titan.label(ctx, @src(), "STAGESPEC.TASK TEMPLATE (PLACEHOLDERS: {task}, {prev}, {feedback})", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        if (!read_only) {
            if (try edit_buf(ctx, @src(), vg.TEXT_BYTES_MAX, &st.task, titan.TextField
                .new(.none).tag("workflows_insp_task").label("Task prompt").placeholder("Describe stage task…")))
                mutated = true;
        } else {
            _ = try titan.label(ctx, @src(), st.task.get(), .{ .role = .small, .ink_override = tokens.text });
        }
    }
    return mutated;
}

fn draw_routing_tab(
    v: *vg.VisualGraph,
    st: *vg.VisualStage,
    ctx: *Context,
    read_only: bool,
    tokens: titan.themes.SemanticTokens,
) Error!bool {
    var mutated = false;
    var row_tree = elements.open(ctx);
    const grid = try row_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).min_w(0).gap(.md));
    defer grid.end(ctx);

    {
        var c1_tree = elements.open(ctx);
        const c1 = try c1_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).min_w(0).gap(.xs));
        defer c1.end(ctx);
        _ = try titan.label(ctx, @src(), "STAGE ROUTING (.on_ok / .on_fail)", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        if (!read_only) {
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &st.on_ok, titan.TextField
                .new(.none).tag("workflows_route_ok").label(".on_ok").placeholder("done")))
                mutated = true;
            if (try edit_buf(ctx, @src(), vg.ID_BYTES_MAX, &st.on_fail, titan.TextField
                .new(.none).tag("workflows_route_fail").label(".on_fail").placeholder("block")))
                mutated = true;
        }
    }
    {
        var c2_tree = elements.open(ctx);
        const c2 = try c2_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).min_w(0).gap(.xs));
        defer c2.end(ctx);
        _ = try titan.label(ctx, @src(), "ORDER & PARALLEL POLICY", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        if (!read_only) {
            var ord_tree = elements.open(ctx);
            const ord = try ord_tree.begin_free(ctx, div().at(@src()).flex_row().gap(.xs));
            defer ord.end(ctx);
            if (try titan.Button.draw(ctx, @src(), "Move Earlier", .{
                .tag = "workflows_stage_up",
                .variant = .subtle,
                .size = .compact,
                .role = .small,
                .disabled = v.selected == 0,
            })) {
                if (v.reorder_stage(v.selected, -1)) mutated = true;
            }
            if (try titan.Button.draw(ctx, @src(), "Move Later", .{
                .tag = "workflows_stage_down",
                .variant = .subtle,
                .size = .compact,
                .role = .small,
                .disabled = v.selected + 1 >= v.stage_count,
            })) {
                if (v.reorder_stage(v.selected, 1)) mutated = true;
            }
            if (st.kind == .parallel) {
                var pol_idx: u32 = @backingInt(st.policy);
                if (try titan.Segmented.new(&pol_idx, &POLICY_LABELS)
                    .tag("workflows_insp_policy")
                    .accessible_label("Parallel policy")
                    .show(ctx, @src()))
                {
                    st.policy = @fromBackingInt(@as(u8, @intCast(pol_idx)));
                    mutated = true;
                }
            }
        }
    }
    return mutated;
}

fn draw_externals_tab(
    v: *vg.VisualGraph,
    st: *vg.VisualStage,
    ctx: *Context,
    read_only: bool,
    tokens: titan.themes.SemanticTokens,
) Error!bool {
    var row_tree = elements.open(ctx);
    const grid = try row_tree.begin_free(ctx, div().at(@src()).flex_row().w(.grow).min_w(0).gap(.md));
    defer grid.end(ctx);

    {
        var c1_tree = elements.open(ctx);
        const c1 = try c1_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).min_w(0).gap(.xs));
        defer c1.end(ctx);
        _ = try titan.label(ctx, @src(), "ATTACHED EXTERNAL TOOLS (CANVAS SATELLITES)", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        if (st.external_count == 0) {
            _ = try titan.label(ctx, @src(), "None attached — self-contained stage.", .{
                .role = .small,
                .ink_override = tokens.faint,
            });
        }
        for (st.externals[0..st.external_count], 0..) |*ex, ei| {
            var eb: [96]u8 = undefined;
            const el = std.mem.print(&eb, "{s} · {s} ×", .{ @tagName(ex.kind), ex.label.get() }) catch ex.label.get();
            if (try titan.Button.draw(ctx, @src(), el, .{
                .key = .{ .number = ei },
                .variant = .secondary,
                .size = .compact,
                .role = .small,
                .disabled = read_only,
            })) {
                _ = st.remove_external(ei);
                ctx.refresh(@src());
                break;
            }
        }
    }
    if (!read_only) {
        var c2_tree = elements.open(ctx);
        const c2 = try c2_tree.begin_free(ctx, div().at(@src()).flex_col().w(.grow).min_w(0).gap(.xs));
        defer c2.end(ctx);
        _ = try titan.label(ctx, @src(), "QUICK ATTACH SATELLITE", .{
            .role = .small,
            .ink_override = tokens.faint,
        });
        var q_tree = elements.open(ctx);
        const qr = try q_tree.begin_free(ctx, div().at(@src()).flex_row().gap(.xs));
        defer qr.end(ctx);
        if (try titan.Button.draw(ctx, @src(), "+ Web Search", .{
            .tag = "workflows_ext_add_search",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            _ = st.add_external(.search, "Web Search · Docs", "web_search");
            v.camera.ext_mode = .all;
            ctx.refresh(@src());
        }
        if (try titan.Button.draw(ctx, @src(), "+ Ask @agent", .{
            .tag = "workflows_ext_add_agent",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            _ = st.add_external(.agent, "Ask @review", "review");
            v.camera.ext_mode = .all;
            ctx.refresh(@src());
        }
        if (try titan.Button.draw(ctx, @src(), "+ MCP", .{
            .tag = "workflows_ext_add_mcp",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            _ = st.add_external(.mcp, "MCP · github", "mcp://github");
            v.camera.ext_mode = .all;
            ctx.refresh(@src());
        }
    }
    return false;
}
