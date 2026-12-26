//! Draws the Workflows Studio: the header with its tabs, and the catalog, builder or runs below.
const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const page_tabs = @import("../settings/page_tabs.zig");
const Studio = @import("Studio.zig");
const board_view = @import("board_view.zig");

const wire = ymir_client.wire;
const elements = titan.elements;
const div = elements.div;
const components = titan.components;
const Allocator = std.mem.Allocator;
const ColorToken = titan.command.ColorToken;
const Context = titan.Context;
pub const Error = board_view.Error;
const Tone = titan.badges.Tone;

const TAG_BYTES_MAX = 64;
const LINE_BYTES_MAX = 512;
const MODAL_WIDTH = 1120;
const MODAL_HEIGHT = 760;
const SIDE_WIDTH = 340;
const SIDE_CELLS = 34;
/// Below this width the side column goes under the main one.
const NARROW_WIDTH = 720;
const NARROW_CELLS = 72;
const TICK_MS = 1000;

const TABS = [_][]const u8{ "Catalog", "Builder", "Runs" };
const TIERS = [_][]const u8{ "All", "Project", "User", "Bundled" };
const EFFORTS = blk: {
    const names = std.meta.fieldNames(wire.SubagentEffort);
    var items: [names.len + 1][]const u8 = undefined;
    items[0] = "default";
    for (names, items[1..]) |name, *item| item.* = name;
    break :blk items;
};
comptime {
    std.debug.assert(TABS.len == std.meta.fieldNames(Studio.StudioTab).len);
    std.debug.assert(TIERS.len == std.meta.fieldNames(wire.WorkflowTier).len + 1);
}

pub fn modal_max_size(metrics: *const titan.metrics.Metrics) titan.metrics.Size {
    return .{ .width = metrics.px(MODAL_WIDTH, 120), .height = metrics.px(MODAL_HEIGHT, 44) };
}

pub fn draw(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
    now_ms: i64,
    size: titan.metrics.Size,
) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const narrow = size.width < ctx.metrics.px(NARROW_WIDTH, NARROW_CELLS);

    if (pixels) {
        try draw_pixel_shell(studio, ctx, gpa, now_ms, size, narrow);
        return;
    }

    const inner: titan.element.Sizing = .{
        .fixed = @max(1, size.width - 2 * ctx.metrics.gap(.compact_height)),
    };
    const root = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_col()
        .w(.{ .fixed = size.width }).h(.{ .fixed = size.height })
        .p(.compact_height).gap(.sm));
    defer root.end(ctx);
    {
        const header = try elements.open(ctx).begin_and_close(ctx, components.DialogHeader.new(
            "Workflows Studio",
            .{ .width = inner, .title_tag = "workflows_title" },
        ).at(@src()));
        defer header.end(ctx);
        try page_tabs.pop_button(ctx, &studio.popped, "workflows_pop_out");
        if (!studio.popped and try titan.IconButton.button(ctx, @src(), .close, .{
            .tag = "workflows_close",
            .tooltip_text = "Close (Esc)",
            .accessible_label = "Close",
        })) return close(studio, ctx);
    }
    {
        const bar = try row(ctx, @src(), .md);
        defer bar.end(ctx);
        var tab: u32 = @backingInt(studio.tab);
        if (try titan.Segmented.new(&tab, &TABS).tag("workflows_tab").show(ctx, @src())) {
            studio.select_tab(@fromBackingInt(@intCast(tab)));
            ctx.refresh(@src());
        }
        try components.CutLabel.show(ctx, @src(), studio.notice.text.get(), .{
            .tag = "workflows_notice",
            .role = .small,
            .color = studio.notice.color,
        });
    }
    switch (studio.tab) {
        .catalog => try draw_catalog(studio, ctx, gpa),
        .builder => try draw_builder(studio, ctx, gpa, size, narrow),
        .runs => try draw_runs(studio, ctx, now_ms, narrow),
    }
}

/// Full-bleed Workbench v2 pixel-mode Builder shell (Prototype Image #2):
/// Left 220px `.zon` file sidebar + right builder toolbar / canvas / collapsible inspector.
/// No old `Catalog | Builder | Runs` modal segmented header.
fn draw_pixel_shell(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
    now_ms: i64,
    size: titan.metrics.Size,
    narrow: bool,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const root = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).flex_row()
        .w(.{ .fixed = size.width }).h(.{ .fixed = size.height })
        .min_w(0).min_h(0)
        .fill_override(tokens.canvas));
    defer root.end(ctx);

    if (!narrow) {
        try board_view.draw_sidebar(studio, ctx, gpa);
    }

    var main_tree = elements.open(ctx);
    const main = try main_tree.begin_free(ctx, div().at(@src())
        .flex_col().w(.grow).h(.grow).min_w(0).min_h(0));
    defer main.end(ctx);

    if (studio.visual.create_open) {
        try draw_aux_top_bar(studio, ctx, "New Workflow (.zon)");
        var pad_tree = elements.open(ctx);
        const pad = try pad_tree.begin_free(ctx, div().at(@src())
            .flex_col().w(.grow).h(.grow).min_h(0).p(.sm).overflow_y_scroll());
        defer pad.end(ctx);
        try board_view.draw_create_panel(studio, ctx, gpa);
        return;
    }

    switch (studio.tab) {
        .builder => try draw_builder(studio, ctx, gpa, size, narrow),
        .catalog => {
            try draw_aux_top_bar(studio, ctx, "Workflow Catalog");
            var pad_tree = elements.open(ctx);
            const pad = try pad_tree.begin_free(ctx, div().at(@src())
                .flex_col().w(.grow).h(.grow).min_h(0).p(.sm).gap(.sm));
            defer pad.end(ctx);
            try draw_catalog(studio, ctx, gpa);
        },
        .runs => {
            try draw_aux_top_bar(studio, ctx, "Live Workflow Runs");
            var pad_tree = elements.open(ctx);
            const pad = try pad_tree.begin_free(ctx, div().at(@src())
                .flex_col().w(.grow).h(.grow).min_h(0).p(.sm).gap(.sm));
            defer pad.end(ctx);
            try draw_runs(studio, ctx, now_ms, narrow);
        },
    }
}

fn draw_aux_top_bar(studio: *Studio, ctx: *Context, title: []const u8) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var bar_tree = elements.open(ctx);
    const bar = try bar_tree.begin_free(ctx, div().at(@src())
        .flex_row().w(.grow).items_center().px(.sm).py(.xs).gap(.sm)
        .border_1().border_sides(.{ .bottom = true })
        .fill_override(tokens.surface_2).border_rgba(tokens.border_soft));
    defer bar.end(ctx);

    if (studio.tab != .builder or studio.visual.create_open) {
        if (try titan.Button.draw(ctx, @src(), "← Builder", .{
            .tag = "workflows_back_builder",
            .variant = .subtle,
            .size = .compact,
            .role = .small,
        })) {
            studio.visual.create_open = false;
            studio.select_tab(.builder);
            ctx.refresh(@src());
        }
    }
    _ = try titan.label(ctx, @src(), title, .{
        .tag = "workflows_title",
        .role = .ui,
        .ink_override = tokens.strong,
        .wrap = .none,
    });
    if (studio.notice.text.len > 0) {
        try components.CutLabel.show(ctx, @src(), studio.notice.text.get(), .{
            .tag = "workflows_notice",
            .role = .small,
            .color = studio.notice.color,
        });
    }
    try titan.spacer(ctx, @src(), .none);
    try page_tabs.pop_button(ctx, &studio.popped, "workflows_pop_out");
    if (!studio.popped and try titan.IconButton.button(ctx, @src(), .close, .{
        .tag = "workflows_close",
        .tooltip_text = "Close (Esc)",
        .accessible_label = "Close",
    })) close(studio, ctx);
}

pub fn close(studio: *Studio, ctx: *Context) void {
    studio.open = false;
    ctx.focus = .none;
    ctx.refresh(@src());
}

// The parts that the three tabs share.

const Box = elements.Tree;

fn row(ctx: *Context, comptime src: std.lang.SourceLocation, gap: titan.metrics.Space) Error!Box {
    return elements.open(ctx).begin_and_close(ctx, div().at(src).flex_row()
        .w(.grow).gap(gap).items_center());
}

fn column(ctx: *Context, comptime src: std.lang.SourceLocation, tag: []const u8) Error!Box {
    return elements.open(ctx).begin_and_close(ctx, div().at(src).tag(tag).flex_col()
        .w(.grow).h(.grow).min_w(0).min_h(0).gap(.md).overflow_y_scroll());
}

fn side_column(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    tag: []const u8,
    narrow: bool,
) Error!Box {
    const width: titan.element.Sizing = if (narrow)
        .grow
    else
        .{ .fixed = ctx.metrics.px(SIDE_WIDTH, SIDE_CELLS) };
    return elements.open(ctx).begin_and_close(ctx, div().at(src).tag(tag).flex_col()
        .w(width).h(.grow).min_h(0).gap(.md).overflow_y_scroll());
}

fn body(ctx: *Context, comptime src: std.lang.SourceLocation, narrow: bool) Error!Box {
    // `open` comes first: `div` needs its window.
    const tree = elements.open(ctx);
    const box = div().at(src).w(.grow).h(.grow).min_h(0).gap(.lg);
    return tree.begin_and_close(ctx, if (narrow) box.flex_col() else box.flex_row());
}

fn small(ctx: *Context, comptime src: std.lang.SourceLocation, text: []const u8) Error!void {
    if (text.len == 0) return;
    _ = try titan.label(ctx, src, text, .{ .role = .small, .color = .muted });
}

fn tag_of(buffer: *[TAG_BYTES_MAX]u8, comptime name: []const u8, index: usize) []const u8 {
    return std.mem.print(buffer, name ++ ".{d}", .{index}) catch unreachable;
}

/// `text` with its own bytes: the field needs a buffer for the frame.
fn text_field(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    comptime bytes_max: u32,
    text: *Studio.Text(bytes_max),
    field: titan.TextField,
) Error!titan.TextField.Result {
    var buffer: titan.TextField.TextBuffer = .{ .bytes = &text.bytes, .len = text.len };
    const result = try field.value(&buffer).show(ctx, src);
    text.len = buffer.len;
    return result;
}

fn tier_name(tier: wire.WorkflowTier) []const u8 {
    return TIERS[@as(usize, @backingInt(tier)) + 1];
}

fn tier_tone(tier: wire.WorkflowTier) Tone {
    return switch (tier) {
        .project => .accent,
        .user => .success,
        .bundled => .neutral,
    };
}

fn duration(buffer: *[32]u8, ms: i64) []const u8 {
    const seconds: u64 = @intCast(@divFloor(@max(0, ms), std.time.ms_per_s));
    const shown = if (seconds < 60)
        std.mem.print(buffer, "{d}s", .{seconds})
    else if (seconds < 3600)
        std.mem.print(buffer, "{d}m {d:0>2}s", .{ seconds / 60, seconds % 60 })
    else
        std.mem.print(buffer, "{d}h {d:0>2}m", .{ seconds / 3600, (seconds / 60) % 60 });
    return shown catch unreachable;
}

/// One node of a graph and the edges that leave it.
const Node = struct {
    index: usize,
    id: []const u8,
    kind: wire.WorkflowStageKind,
    role: []const u8,
    /// Null in the builder: the graph does not run.
    state: ?wire.WorkflowStageState = null,
    elapsed_ms: ?i64 = null,
    active: bool = false,
};

fn stage_label(state: wire.WorkflowStageState) []const u8 {
    return switch (state) {
        .waiting => "waiting gate",
        .pending, .running, .done, .failed, .cancelled => @tagName(state),
    };
}

fn stage_tone(state: wire.WorkflowStageState) Tone {
    return switch (state) {
        .pending, .cancelled => .neutral,
        .running => .accent,
        .waiting => .warning,
        .done => .success,
        .failed => .danger,
    };
}

fn run_tone(state: wire.WorkflowRunState) Tone {
    return switch (state) {
        .queued, .sleeping, .cancelled => .neutral,
        .running => .accent,
        .paused => .warning,
        .done => .success,
        .failed, .died => .danger,
    };
}

fn draw_node(ctx: *Context, node: Node, edges: []const wire.WorkflowEdge) Error!void {
    var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
    const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(node.index)
        .tag(tag_of(&tag_bytes, "workflows_stage", node.index)).flex_col().w(.grow)
        .p(.md).gap(.xs).bg(.surface).rounded(.card).border_1()
        .border_color(if (node.active) .accent else .border));
    defer card.end(ctx);
    {
        const head = try row(ctx, @src(), .sm);
        defer head.end(ctx);
        try components.CutLabel.show(ctx, @src(), node.id, .{ .color = .strong });
        if (node.elapsed_ms) |ms| {
            var buffer: [32]u8 = undefined;
            try small(ctx, @src(), duration(&buffer, ms));
        }
        if (node.state) |state| {
            try titan.Badge.draw(ctx, @src(), stage_label(state), .{
                .tone = stage_tone(state),
            });
        }
    }
    var line: [LINE_BYTES_MAX]u8 = undefined;
    try small(ctx, @src(), if (node.role.len == 0)
        @tagName(node.kind)
    else
        std.mem.print(&line, "{t} · {s}", .{ node.kind, node.role }) catch @tagName(node.kind));
    for (edges, 0..) |edge, index| {
        if (!std.mem.eql(u8, edge.from, node.id)) continue;
        const text = std.mem.print(&line, "{s} → {s}", .{
            switch (edge.label) {
                .ok => "on ok",
                .fail => "on fail",
            },
            edge.to,
        }) catch edge.to;
        _ = try titan.label(ctx, @src(), text, .{
            .key = .{ .number = index },
            .role = .small,
            .color = switch (edge.label) {
                .ok => .success,
                .fail => .danger,
            },
        });
    }
}

// The catalog.

fn draw_catalog(studio: *Studio, ctx: *Context, gpa: Allocator) Error!void {
    {
        const bar = try row(ctx, @src(), .md);
        defer bar.end(ctx);
        _ = try text_field(ctx, @src(), Studio.QUERY_BYTES_MAX, &studio.query, titan.TextField
            .new(.none).tag("workflows_search").placeholder("Search workflows")
            .label("Search workflows"));
        if (try titan.Segmented.new(&studio.tier_filter, &TIERS).tag("workflows_tier")
            .show(ctx, @src())) ctx.refresh(@src());
        if (try titan.Button.draw(ctx, @src(), "Refresh", .{
            .tag = "workflows_refresh",
            .loading = studio.busy(.catalog),
        })) {
            studio.wanted.insert(.catalog);
            ctx.refresh(@src());
        }
    }
    const list = try column(ctx, @src(), "workflows_catalog");
    defer list.end(ctx);
    const entries = studio.entries();
    if (studio.catalog == null) {
        if (studio.busy(.catalog)) {
            return components.LoadingRow.show(ctx, @src(), "Reading workflows…", .{});
        }
        return small(ctx, @src(), "The catalog is not here. Press Refresh to read it.");
    }
    var shown: u32 = 0;
    for (std.enums.values(wire.WorkflowTier)) |tier| {
        var count: u32 = 0;
        for (entries, 0..) |*entry, index| {
            if (entry.tier != tier or !studio.shows(entry)) continue;
            if (count == 0) {
                _ = try titan.label(ctx, @src(), tier_name(tier), .{
                    .key = .{ .number = @backingInt(tier) },
                    .role = .bold,
                    .color = .muted,
                });
            }
            count += 1;
            try draw_entry(studio, ctx, gpa, entry, index);
        }
        shown += count;
    }
    if (shown == 0) try small(ctx, @src(), if (entries.len == 0)
        "No workflows yet. Add a .zon file to .ymir/workflows/."
    else
        "No workflow matches. Change the search or the tier.");
}

fn draw_entry(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
    entry: *const wire.WorkflowCatalogEntry,
    index: usize,
) Error!void {
    var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
    const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(index)
        .tag(tag_of(&tag_bytes, "workflows_entry", index)).flex_col().w(.grow)
        .p(.md).gap(.xs).bg(.surface).rounded(.card).border_1().border_color(.border));
    defer card.end(ctx);
    {
        const head = try row(ctx, @src(), .sm);
        defer head.end(ctx);
        try components.CutLabel.show(ctx, @src(), entry.name, .{ .color = .strong });
        try titan.Badge.draw(ctx, @src(), tier_name(entry.tier), .{
            .tone = tier_tone(entry.tier),
        });
        if (entry.parse_error != null) {
            try titan.Badge.draw(ctx, @src(), "Broken", .{
                .tag = tag_of(&tag_bytes, "workflows_broken", index),
                .tone = .warning,
            });
        }
        if (try titan.Button.draw(ctx, @src(), "Edit", .{
            .tag = tag_of(&tag_bytes, "workflows_edit", index),
        })) {
            studio.request_open(entry.name, entry.tier);
            ctx.refresh(@src());
        }
        if (try titan.Button.draw(ctx, @src(), "Run", .{
            .tag = tag_of(&tag_bytes, "workflows_run", index),
            .disabled = entry.parse_error != null,
        })) {
            studio.open_form(gpa, entry) catch |err| switch (err) {
                error.OutOfMemory => studio.say(.danger, "Not enough memory for the form", .{}),
            };
            ctx.refresh(@src());
        }
    }
    if (entry.description.len > 0) {
        _ = try titan.label(ctx, @src(), entry.description, .{ .role = .small });
    }
    if (entry.parse_error) |problem| {
        _ = try titan.label(ctx, @src(), problem, .{ .role = .small, .color = .warning });
    }
    var line: [LINE_BYTES_MAX]u8 = undefined;
    if (entry.when.len > 0) {
        try small(ctx, @src(), std.mem.print(&line, "When: {s}", .{entry.when}) catch entry.when);
    }
    try small(ctx, @src(), entry_facts(entry, &line));
    try small(ctx, @src(), entry.stages_summary);
    const form = if (studio.form) |*form| form else return;
    if (form.tier == entry.tier and std.mem.eql(u8, form.name, entry.name)) {
        try draw_form(studio, ctx, form);
    }
}

/// The number of the required inputs, then the tags that fit in `buffer`.
fn entry_facts(entry: *const wire.WorkflowCatalogEntry, buffer: *[LINE_BYTES_MAX]u8) []const u8 {
    var required: u32 = 0;
    for (entry.inputs) |input| required += @intFromBool(input.required);
    var w: std.Io.Writer = .fixed(buffer);
    w.print("{d} required input{s}", .{
        required, if (required == 1) "" else "s",
    }) catch unreachable;
    for (entry.tags) |tag| w.print(" · #{s}", .{tag}) catch break;
    return w.buffered();
}

fn draw_form(studio: *Studio, ctx: *Context, form: *Studio.Form) Error!void {
    const box = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("workflows_form").flex_col().w(.grow).pt(.md).gap(.sm));
    defer box.end(ctx);
    var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
    for (form.inputs, form.values, 0..) |input, *value, index| {
        const field = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(index)
            .flex_col().w(.grow).gap(.xs));
        defer field.end(ctx);
        {
            const head = try row(ctx, @src(), .sm);
            defer head.end(ctx);
            _ = try titan.label(ctx, @src(), input.name, .{});
            if (input.required) try small(ctx, @src(), "required");
            try components.CutLabel.show(ctx, @src(), input.description, .{
                .role = .small,
                .color = .muted,
            });
        }
        _ = try titan.Editor.new(.none).value(value).lines(1)
            .tag(tag_of(&tag_bytes, "workflows_input", index))
            .label(input.name).placeholder(input.default orelse "").show(ctx, @src());
    }
    {
        const options = try row(ctx, @src(), .md);
        defer options.end(ctx);
        _ = try text_field(ctx, @src(), Studio.MODEL_BYTES_MAX, &form.model, titan.TextField
            .new(.none).tag("workflows_model").placeholder("Model: default").label("Model"));
        _ = try components.Select.new(&form.effort, &EFFORTS).tag("workflows_effort")
            .show(ctx, @src());
    }
    const actions = try row(ctx, @src(), .sm);
    defer actions.end(ctx);
    if (try titan.Button.draw(ctx, @src(), "Start run", .{
        .tag = "workflows_start",
        .variant = .primary,
        .loading = studio.busy(.start),
    })) {
        studio.request_start();
        ctx.refresh(@src());
    }
    if (try titan.Button.draw(ctx, @src(), "Cancel", .{ .tag = "workflows_form_close" })) {
        studio.close_form();
        ctx.refresh(@src());
    }
}

// The builder.

/// The number of source lines that fit in the pane of the last layout. The editor draws no more
/// lines than it is told, whatever its height is.
fn source_lines(ctx: *const Context, pane_id: titan.Id) ?u16 {
    const pane = ctx.box_of(pane_id) orelse return null;
    const line = @max(1, ctx.label_size(.{ .role = .ui }, " ").height);
    const lines = @floor((pane.height - 2 * ctx.metrics.gap(.text_pad)) / line);
    return @trunc(std.math.clamp(lines, 1, titan.Editor.LINES_MAX));
}

fn draw_builder(
    studio: *Studio,
    ctx: *Context,
    gpa: Allocator,
    size: titan.metrics.Size,
    narrow: bool,
) Error!void {
    const builder = &studio.builder;
    const pixels = ctx.metrics.unit == .pixel;

    if (pixels) {
        try board_view.draw_builder_toolbar(studio, ctx, gpa, close);
        // When opening Workflows Studio fresh with no file loaded yet, populate the starter
        // lane visual graph so the interactive dot-grid canvas is immediately alive.
        const awaiting_open = studio.busy(.open) or studio.wanted.contains(.open) or
            studio.pending_open.len > 0;
        if (!builder.loaded and !awaiting_open and builder.auto_seed_starter) {
            if (studio.visual.stage_count == 0) {
                studio.visual.seed_template(
                    .lane,
                    "Plan, implement, check, review, and merge with gate",
                    .inherit,
                );
            }
            if (builder.name.len == 0) builder.name = .of("lane");
            studio.apply_visual_to_source(gpa) catch |err| switch (err) {
                error.OutOfMemory => studio.say(.danger, "Out of memory", .{}),
            };
            builder.saved_version = builder.source.version;
            builder.validated_version = builder.source.version;
        }
        try board_view.draw_validation_banner(studio, ctx);
        if (!builder.loaded) {
            if (awaiting_open) {
                return components.LoadingRow.show(ctx, @src(), "Reading the workflow…", .{});
            }
            try small(
                ctx,
                @src(),
                "Select a workflow from the sidebar or click + New .zon to create one.",
            );
            return;
        }
    } else {
        if (!builder.loaded) {
            if (studio.busy(.open)) {
                return components.LoadingRow.show(ctx, @src(), "Reading the workflow…", .{});
            }
            try small(
                ctx,
                @src(),
                "Press Edit on a workflow of the catalog to open it here, or create a new .zon.",
            );
            return;
        }
        try draw_builder_bar(studio, ctx);
    }

    const pixel_zon = pixels and builder.format == .zon;
    const split_mode = if (pixel_zon) studio.visual.split_mode else .code;

    var main_body_tree = elements.open(ctx);
    const main_body = try main_body_tree.begin_free(ctx, div().at(@src())
        .flex_col().w(.grow).h(.grow).min_w(0).min_h(0)
        .p(if (pixels) .xs else .none).gap(.xs));
    defer main_body.end(ctx);

    const box = try body(ctx, @src(), narrow);
    defer box.end(ctx);

    // Left / Interactive Dot-Grid DAG Canvas (in Graph or Split mode)
    if (pixel_zon and split_mode != .code) {
        var left_tree = elements.open(ctx);
        const left = try left_tree.begin_free(ctx, div().at(@src())
            .flex_col().w(.grow).h(.grow).min_w(0).min_h(0).gap(.xs));
        defer left.end(ctx);

        try board_view.draw_visual_board(studio, ctx, gpa);
        try board_view.draw_stage_inspector(studio, ctx, gpa);
    }

    var source_changed = false;
    // Right / Live `.zon` Code Editor (in Split or Code mode)
    if (!pixel_zon or (split_mode != .graph and builder.loaded)) {
        const zon_width: titan.element.Sizing = if (pixel_zon and split_mode == .split and !narrow)
            .{ .fixed = ctx.metrics.px(380, 38) }
        else
            .grow;
        const pane_id = try ctx.make_id(@src(), .none);
        const lines = source_lines(ctx, pane_id);
        if (lines == null or !std.meta.eql(builder.drawn_size, size)) ctx.refresh(@src());
        builder.drawn_size = size;
        const pane = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
            .with_id(pane_id).tag("workflows_zon_pane")
            .flex_col().w(zon_width).h(.grow).min_w(0).min_h(0).gap(.xs));
        defer pane.end(ctx);

        if (pixel_zon) {
            {
                const tokens = titan.themes.tokens_of(&ctx.options.theme);
                var zh_tree = elements.open(ctx);
                const zh = try zh_tree.begin_free(ctx, div().at(@src())
                    .flex_row().w(.grow).items_center().px(.sm).py(.xs).gap(.xs)
                    .rounded(.field).border_1()
                    .fill_override(tokens.surface_2).border_rgba(tokens.border_soft));
                defer zh.end(ctx);
                var fname_buf: [Studio.NAME_BYTES_MAX + 12]u8 = undefined;
                const fname = std.mem.print(&fname_buf, "◈ {s}.zon", .{builder.name.get()}) catch "workflow.zon";
                _ = try titan.label(ctx, @src(), fname, .{
                    .role = .small,
                    .ink_override = tokens.strong,
                    .wrap = .none,
                });
                try titan.spacer(ctx, @src(), .none);
                if (try titan.Button.draw(ctx, @src(), "Copy .zon", .{
                    .tag = "workflows_copy_zon",
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                })) {
                    const txt = builder.source.text();
                    if (txt.len > 0) {
                        try ctx.copy(txt);
                        studio.say(.success, "Copied {s}.zon", .{builder.name.get()});
                    }
                    ctx.refresh(@src());
                }
            }
            try draw_diagnostics(studio, ctx);
        }

        const read_only = builder.read_only() or studio.busy(.open);
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.action != .press or key.code != .codepoint or key.codepoint != 's') continue;
            if (!key.mods.is_command()) continue;
            ctx.handle(event, @src());
            studio.request_save(builder.tier);
            ctx.refresh(@src());
        }
        var editor = titan.Editor.new(.none).value(&builder.source).tag("workflows_source")
            .label("Workflow source").code(.{}).lines(lines orelse 1).height(.grow)
            .read_only(read_only);
        if (builder.focus_source) editor = editor.focus(true);
        builder.focus_source = false;
        const typed = try editor.show(ctx, @src());
        source_changed = typed.changed;
        if (typed.changed) {
            studio.sync_visual_from_source(gpa);
            ctx.refresh(@src());
        }
    }
    if (studio.validate_due(ctx.now_ms, source_changed)) |due_ms| ctx.wake_at(due_ms, @src());

    // Non-pixel or Lua fallback graph column
    if (!pixel_zon) {
        const side = try side_column(ctx, @src(), "workflows_check", narrow);
        defer side.end(ctx);
        try draw_diagnostics(studio, ctx);
        const graph = builder.graph() orelse {
            return small(ctx, @src(), "No graph: the source has no valid stages.");
        };
        if (builder.broken != null) {
            try small(ctx, @src(), "This is the graph of the last valid source.");
        }
        for (graph.stages, 0..) |stage, index| {
            try draw_node(ctx, .{
                .index = index,
                .id = stage.id,
                .kind = stage.kind,
                .role = stage.role,
            }, graph.edges);
        }
    }
}

fn draw_builder_bar(studio: *Studio, ctx: *Context) Error!void {
    const builder = &studio.builder;
    const bar = try row(ctx, @src(), .sm);
    defer bar.end(ctx);
    const named = try text_field(ctx, @src(), Studio.NAME_BYTES_MAX, &builder.name, titan.TextField
        .new(.none).tag("workflows_name").label("Workflow name").placeholder("Workflow name")
        .disabled(builder.format == .lua));
    if (named.changed) builder.replace_tier = null;
    try titan.Badge.draw(ctx, @src(), tier_name(builder.tier), .{
        .tag = "workflows_builder_tier",
        .tone = tier_tone(builder.tier),
    });
    if (builder.format == .lua) {
        return small(ctx, @src(), "Lua workflows are read-only here");
    }
    if (builder.dirty()) {
        if (try titan.Button.draw(ctx, @src(), "Discard changes", .{
            .tag = "workflows_discard",
            .variant = .danger,
        })) {
            studio.discard();
            ctx.refresh(@src());
        }
    }
    const fork = builder.tier == .bundled;
    const saving = studio.busy(.save);
    for ([_]wire.WorkflowTier{ .user, .project }) |tier| {
        const project = tier == .project;
        const text = if (fork)
            if (project) "Fork to Project" else "Fork to User"
        else if (project) "Save to Project" else "Save to User";
        if (try titan.Button.draw(ctx, @src(), text, .{
            .key = .{ .number = @backingInt(tier) },
            .tag = if (project) "workflows_save_project" else "workflows_save_user",
            .variant = if (project) .primary else .secondary,
            .loading = saving and builder.save_tier == tier,
            .disabled = saving,
        })) {
            studio.request_save(tier);
            ctx.refresh(@src());
        }
    }
}

fn draw_diagnostics(studio: *Studio, ctx: *Context) Error!void {
    const builder = &studio.builder;
    const result = builder.result() orelse return;
    if (studio.busy(.validate) or builder.validate_at_ms != 0) {
        try small(ctx, @src(), "Checking…");
    } else if (result.diagnostics.len == 0) {
        _ = try titan.label(ctx, @src(), "The source is valid", .{
            .tag = "workflows_valid",
            .role = .small,
            .color = .success,
        });
    }
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    // The host marks a source that it accepts as ok: its diagnostics are then warnings.
    const color: ColorToken = if (result.ok) .warning else .danger;
    const fill = if (result.ok) tokens.warning_soft else tokens.danger_soft;
    var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
    for (result.diagnostics, 0..) |problem, index| {
        const tag = tag_of(&tag_bytes, "workflows_problem", index);
        const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(index)
            .tag(tag).flex_col().w(.grow).p(.md).gap(.xs).rounded(.card).fill_override(fill));
        defer card.end(ctx);
        _ = try titan.label(ctx, @src(), problem.message, .{ .role = .small, .color = color });
        const place = try row(ctx, @src(), .sm);
        defer place.end(ctx);
        var line: [LINE_BYTES_MAX]u8 = undefined;
        if (problem.line > 0) {
            const at = std.mem.print(&line, "Line {d}, column {d}", .{
                problem.line, problem.col,
            }) catch unreachable;
            if (try titan.Button.draw(ctx, @src(), at, .{
                .tag = tag_of(&tag_bytes, "workflows_goto", index),
                .variant = .link,
                .size = .compact,
                .role = .small,
            })) {
                builder.go_to(problem.line, problem.col);
                ctx.refresh(@src());
            }
        }
        try small(ctx, @src(), problem.field);
    }
}

// The runs.

fn draw_runs(studio: *Studio, ctx: *Context, now_ms: i64, narrow: bool) Error!void {
    if (studio.runs.items.len == 0 and studio.selected_run.len == 0) {
        return small(ctx, @src(), "No workflow runs yet. Start one from the catalog.");
    }
    for (studio.runs.items) |*run| {
        if (run.active()) {
            ctx.wake_at(ctx.now_ms + TICK_MS, @src());
            break;
        }
    }
    const box = try body(ctx, @src(), narrow);
    defer box.end(ctx);
    {
        const side = try side_column(ctx, @src(), "workflows_runs", narrow);
        defer side.end(ctx);
        for (studio.runs.items, 0..) |*run, index| {
            if (try draw_run_row(studio, ctx, run, index, now_ms)) {
                studio.select_run(run.id.get());
                ctx.refresh(@src());
            }
        }
    }
    const detail = try column(ctx, @src(), "workflows_run_detail");
    defer detail.end(ctx);
    if (studio.selected_run.len == 0) {
        return small(ctx, @src(), "Select a run to see its stages.");
    }
    const run = studio.selected() orelse {
        if (studio.busy(.run)) {
            return components.LoadingRow.show(ctx, @src(), "Reading the run…", .{});
        }
        return small(ctx, @src(), "The host has no graph for this run.");
    };
    try draw_run(studio, ctx, run, now_ms);
}

fn draw_run_row(
    studio: *const Studio,
    ctx: *Context,
    run: *const Studio.Run,
    index: usize,
    now_ms: i64,
) Error!bool {
    const line = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).key(index)
        .flex_row().w(.grow).gap(.sm).items_center());
    defer line.end(ctx);
    var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
    const name = if (run.name.len > 0) run.name.get() else run.id.get();
    const picked = try titan.Button.draw(ctx, @src(), name, .{
        .tag = tag_of(&tag_bytes, "workflows_run_row", index),
        .variant = .subtle,
        .on = std.mem.eql(u8, studio.selected_run.get(), run.id.get()),
    });
    const space = try row(ctx, @src(), .none);
    space.end(ctx);
    if (run.elapsed_ms(now_ms)) |ms| {
        var buffer: [32]u8 = undefined;
        try small(ctx, @src(), duration(&buffer, ms));
    }
    try draw_run_state(ctx, run.state);
    return picked;
}

fn draw_run_state(ctx: *Context, state: ?wire.WorkflowRunState) Error!void {
    try titan.Badge.draw(ctx, @src(), if (state) |known| @tagName(known) else "unknown", .{
        .tone = if (state) |known| run_tone(known) else .neutral,
    });
}

fn draw_run(studio: *Studio, ctx: *Context, run: *const Studio.Run, now_ms: i64) Error!void {
    {
        const head = try row(ctx, @src(), .sm);
        defer head.end(ctx);
        try components.CutLabel.show(ctx, @src(), run.name.get(), .{
            .role = .bold,
            .color = .strong,
        });
        try draw_run_state(ctx, run.state);
    }
    try small(ctx, @src(), run.id.get());
    try draw_controls(studio, ctx, run);
    const graph = run.snapshot() orelse {
        if (studio.busy(.run)) {
            return components.LoadingRow.show(ctx, @src(), "Reading the run…", .{});
        }
        return small(ctx, @src(), "The host has no graph for this run.");
    };
    var line: [LINE_BYTES_MAX]u8 = undefined;
    var time: [32]u8 = undefined;
    const facts = std.mem.print(&line, "Iteration {d}/{d} · {s} · ${d:.2}", .{
        graph.iteration,
        graph.max_revisions,
        duration(&time, run.elapsed_ms(now_ms) orelse graph.elapsed_ms),
        graph.cost_usd,
    }) catch unreachable;
    _ = try titan.label(ctx, @src(), facts, .{ .tag = "workflows_run_facts", .role = .small });
    if (graph.pending_gate) |*gate| try draw_gate(studio, ctx, gate);
    if (graph.stages.len == 0) {
        return small(ctx, @src(), "This run has no stage graph: its code has no .zon source.");
    }
    for (graph.stages, 0..) |stage, index| {
        const since_ms = if (stage.state == .running) run.since_graph_ms(now_ms) else 0;
        try draw_node(ctx, .{
            .index = index,
            .id = stage.id,
            .kind = stage.kind,
            .role = stage.role,
            .state = stage.state,
            .elapsed_ms = if (stage.elapsed_ms) |ms| ms + since_ms else null,
            .active = std.mem.eql(u8, stage.id, graph.active_stage),
        }, graph.edges);
    }
}

fn draw_controls(studio: *Studio, ctx: *Context, run: *const Studio.Run) Error!void {
    const bar = try row(ctx, @src(), .sm);
    defer bar.end(ctx);
    const busy = studio.busy(.control);
    if (studio.confirm) |action| {
        const cleanup = action == .cleanup;
        _ = try titan.label(ctx, @src(), if (cleanup)
            "Remove the worktree and the records of this run?"
        else
            "Stop this run now?", .{ .role = .small, .color = .danger });
        if (try titan.Button.draw(ctx, @src(), if (cleanup) "Clean up run" else "Cancel run", .{
            .tag = "workflows_confirm",
            .variant = .danger,
        })) {
            studio.request_control(action);
            ctx.refresh(@src());
        }
        if (try titan.Button.draw(ctx, @src(), "Keep run", .{ .tag = "workflows_keep" })) {
            studio.confirm = null;
            ctx.refresh(@src());
        }
        return;
    }
    const paused = run.state == .paused;
    const active = run.active();
    const ended = !active and run.state != null;
    const buttons = [_]struct {
        action: wire.WorkflowControlAction,
        label: []const u8,
        tag: []const u8,
        on: bool,
    }{
        .{
            .action = .pause,
            .label = "Pause",
            .tag = "workflows_pause",
            .on = active and !paused,
        },
        .{
            .action = .@"resume",
            .label = "Resume",
            .tag = "workflows_resume",
            .on = paused or ended,
        },
        .{ .action = .cancel, .label = "Cancel", .tag = "workflows_cancel", .on = active },
        .{ .action = .cleanup, .label = "Cleanup", .tag = "workflows_cleanup", .on = ended },
    };
    for (buttons, 0..) |button, index| {
        if (!try titan.Button.draw(ctx, @src(), button.label, .{
            .key = .{ .number = index },
            .tag = button.tag,
            .loading = busy and studio.control_action == button.action,
            .disabled = busy or !button.on,
        })) continue;
        switch (button.action) {
            .cancel, .cleanup => studio.confirm = button.action,
            .pause, .@"resume", .patch, .approve_gate, .reject_gate => {
                studio.request_control(button.action);
            },
        }
        ctx.refresh(@src());
    }
}

fn draw_gate(studio: *Studio, ctx: *Context, gate: *const wire.WorkflowPendingGate) Error!void {
    const card = try elements.open(ctx).begin_and_close(ctx, div().at(@src())
        .tag("workflows_gate").flex_col().w(.grow).p(.lg).gap(.sm).rounded(.card)
        .bg(.raised).border_1().border_color(.warning));
    defer card.end(ctx);
    var line: [LINE_BYTES_MAX]u8 = undefined;
    const title = std.mem.print(&line, "Gate {s} waits for you", .{gate.stage_id}) catch
        "A gate waits for you";
    _ = try titan.label(ctx, @src(), title, .{ .role = .small, .color = .warning });
    _ = try titan.label(ctx, @src(), gate.question, .{ .color = .strong });
    if (gate.options.len > 0) {
        const options = try row(ctx, @src(), .sm);
        defer options.end(ctx);
        try small(ctx, @src(), "Answers:");
        var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
        for (gate.options, 0..) |option, index| {
            if (option.len == 0) continue;
            // An answer goes in the note: the host reads it when it cannot choose one itself.
            if (try titan.Button.draw(ctx, @src(), option, .{
                .key = .{ .number = index },
                .tag = tag_of(&tag_bytes, "workflows_option", index),
                .on = std.mem.eql(u8, studio.gate_note.get(), option),
            })) {
                studio.gate_note = .of(option);
                ctx.refresh(@src());
            }
        }
    }
    _ = try text_field(ctx, @src(), Studio.NOTE_BYTES_MAX, &studio.gate_note, titan.TextField
        .new(.none).tag("workflows_note").placeholder("Note (optional)").label("Gate note"));
    const actions = try row(ctx, @src(), .sm);
    defer actions.end(ctx);
    const busy = studio.busy(.control);
    if (try titan.Button.draw(ctx, @src(), "Approve", .{
        .tag = "workflows_approve",
        .variant = .primary,
        .loading = busy and studio.control_action == .approve_gate,
        .disabled = busy,
    })) {
        studio.request_control(.approve_gate);
        ctx.refresh(@src());
    }
    if (try titan.Button.draw(ctx, @src(), "Reject", .{
        .tag = "workflows_reject",
        .variant = .danger,
        .loading = busy and studio.control_action == .reject_gate,
        .disabled = busy,
    })) {
        studio.request_control(.reject_gate);
        ctx.refresh(@src());
    }
}
