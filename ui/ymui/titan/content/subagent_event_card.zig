//! Workbench v2 Subagent / Workflow Completion Event Card (`.sa-ev-card`, HTML 274-348).
//! Renders a semantic 3px left-accented card with status dot/badge, agent role icon, title,
//! duration/tokens/cost/diff pills, expandable summary/KV/findings body, and "Open transcript" CTA.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const themes = @import("ymui").themes;
const DiffStat = @import("diff_stat.zig");

const Context = context.Context;
const Error = context.Error;
const ColorToken = command.ColorToken;
const Icon = command.Icon;
const Key = id_file.Key;
const div = elements.div;

pub const Status = enum(u8) {
    passed,
    failed,
    blocked,
};

pub const Kind = enum(u8) {
    subagent,
    review,
    workflow,
};

pub const Finding = struct {
    cite: []const u8 = "",
    text: []const u8,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "subagent_event_card",
    title: []const u8,
    status: Status = .passed,
    status_label: []const u8 = "",
    kind: Kind = .subagent,
    phases: []const u8 = "",
    duration: []const u8 = "",
    tokens_short: []const u8 = "",
    cost_short: []const u8 = "",
    diff_add: u32 = 0,
    diff_del: u32 = 0,
    time: []const u8 = "",
    summary: []const u8 = "",
    run_id: []const u8 = "",
    revision: []const u8 = "",
    findings: []const Finding = &.{},
    next_step: []const u8 = "",
    expanded: bool = false,
    show_open_transcript: bool = true,
    open_label: []const u8 = "Open transcript ↗",
    width: f32 = 0,
};

pub const Action = enum(u8) {
    none,
    toggle,
    open_transcript,
    cite,
};

pub const Response = struct {
    action: Action = .none,
    cite_index: u32 = 0,
};

fn role_icon(kind: Kind) Icon {
    return switch (kind) {
        .workflow => .layers_2,
        .review => .search,
        .subagent => .bot,
    };
}

fn status_icon(status: Status) Icon {
    return switch (status) {
        .passed => .circle_check,
        .failed => .circle_x,
        .blocked => .triangle_alert,
    };
}

fn status_color(status: Status) ColorToken {
    return switch (status) {
        .passed => .success,
        .failed => .danger,
        .blocked => .tool,
    };
}

fn status_default_label(status: Status) []const u8 {
    return switch (status) {
        .passed => "passed",
        .failed => "failed",
        .blocked => "blocked",
    };
}

fn status_badge_colors(tokens: themes.SemanticTokens, status: Status) struct {
    bg: command.Rgba,
    border: command.Rgba,
    fg: ColorToken,
    accent: command.Rgba,
} {
    return switch (status) {
        .passed => .{
            .bg = tokens.badge_success_bg,
            .border = tokens.badge_success_border,
            .fg = .success,
            .accent = tokens.success,
        },
        .failed => .{
            .bg = tokens.badge_danger_bg,
            .border = tokens.badge_danger_border,
            .fg = .danger,
            .accent = tokens.danger,
        },
        .blocked => .{
            .bg = tokens.badge_warn_bg,
            .border = tokens.badge_warn_border,
            .fg = .tool,
            .accent = tokens.tool,
        },
    };
}

fn icon_el(icon: Icon, color: ColorToken) elements.Element {
    return elements.text(icon.glyph())
        .icon(icon)
        .icon_size(.small)
        .text_color(color)
        .whitespace_nowrap();
}

fn hdr_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 1;
    return ctx.metrics.line + @as(f32, @floatFromInt(ctx.metrics.space(.sm) * 2));
}

fn summary_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 1;
    return ctx.metrics.line + @as(f32, @floatFromInt(ctx.metrics.space(.sm) * 2));
}

fn kv_row_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 2;
    return ctx.metrics.line * 2 + @as(f32, @floatFromInt(ctx.metrics.space(.xs) * 2));
}

fn finding_row_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 1;
    return ctx.metrics.line + @as(f32, @floatFromInt(ctx.metrics.space(.xs) * 2));
}

/// Exact rendered height of `SubagentEventCard.show` for zero-drift timeline virtualization.
pub fn measure_height(ctx: *const Context, options: Options) f32 {
    const pixels = ctx.metrics.unit == .pixel;
    var total: f32 = hdr_height(ctx);
    if (options.summary.len > 0) total += summary_height(ctx);
    if (options.expanded) {
        const has_kv = options.run_id.len > 0 or options.revision.len > 0 or
            options.tokens_short.len > 0 or options.cost_short.len > 0;
        if (has_kv or options.findings.len > 0 or options.next_step.len > 0) {
            const pad_y: f32 = if (pixels) @floatFromInt(ctx.metrics.space(.sm) * 2) else 0;
            const gap_y: f32 = if (pixels) ctx.metrics.gap(.sm) else 0;
            var parts: u32 = 0;
            var body_h: f32 = pad_y;
            if (has_kv) {
                body_h += kv_row_height(ctx);
                parts += 1;
            }
            for (options.findings) |_| {
                if (parts > 0) body_h += gap_y;
                body_h += finding_row_height(ctx);
                parts += 1;
            }
            if (options.next_step.len > 0) {
                if (parts > 0) body_h += gap_y;
                body_h += if (pixels) ctx.metrics.line else 1;
                parts += 1;
            }
            total += body_h;
        }
    }
    return total;
}

/// Renders one Workbench v2 SubagentEventCard (`HTML 274-348, 8340-8398`) and returns any click.
pub fn show(
    ctx: *Context,
    src: std.lang.SourceLocation,
    options: Options,
) Error!Response {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const pixels = ctx.metrics.unit == .pixel;
    const sc = status_badge_colors(tokens, options.status);
    const badge_text = if (options.status_label.len > 0)
        options.status_label
    else
        status_default_label(options.status);

    const card_id = try ctx.make_id(src, options.key);
    const open = elements.open(ctx);
    var outer = div().with_id(card_id).tag(options.tag).flex_row()
        .w(if (options.width > 0) .{ .fixed = options.width } else .grow)
        .overflow_x_hidden();
    if (pixels) {
        outer = outer.rounded(.card).bg(.bubble).fill_override(tokens.surface_2)
            .border(.thin).border_color(.border).border_override(tokens.border)
            .overlay_border();
    }
    const card_tree = try open.begin_and_close(ctx, outer);
    defer card_tree.end(ctx);

    var response: Response = .{};

    // 3px semantic left accent strip (`.sa-ev-card.{passed,failed,blocked}`)
    if (pixels) {
        var strip_tree = elements.open(ctx);
        defer strip_tree.close();
        try strip_tree.lower(ctx, div().at(@src()).w(.{ .fixed = 3 }).h(.grow)
            .bg(.accent).fill_override(sc.accent));
    }

    const col_open = elements.open(ctx);
    const col_tree = try col_open.begin_and_close(
        ctx,
        div().at(@src()).flex_col().w(.grow).overflow_x_hidden(),
    );
    defer col_tree.end(ctx);

    // Header row (`.sa-ev-hdr`)
    const hdr_id = try ctx.make_id(@src(), options.key);
    const hdr_hit = try element.interact(ctx, @src(), hdr_id, .{ .tab = null });
    const hdr_bg = if (hdr_hit.hovered) tokens.hover else tokens.surface;
    {
        const hdr_open = elements.open(ctx);
        var hdr = div().at(@src()).flex_row().w(.grow)
            .h(.{ .fixed = hdr_height(ctx) }).items_center().gap(.sm);
        if (pixels) {
            hdr = hdr.px(.md).bg(.surface).fill_override(hdr_bg);
        }
        const hdr_tree = try hdr_open.begin_and_close(ctx, hdr);
        defer hdr_tree.end(ctx);

        // Clickable left cluster (role icon + title + status badge + phases)
        var left_tree = elements.open(ctx);
        defer left_tree.close();
        var left = div().with_id(hdr_id).hit(hdr_hit).tag("sa_ev_hdr").semantic(.button)
            .accessible_label(options.title).flex_row().w(.grow).items_center().gap(.sm)
            .overflow_x_hidden()
            .child(icon_el(role_icon(options.kind), sc.fg))
            .child(elements.text(options.title).text_role(.ui).text_color(.strong)
            .whitespace_nowrap());

        var badge = div().at(@src()).flex_row().items_center().gap(.xs).px(.sm);
        if (pixels) {
            badge = badge.rounded(.pill).bg(.hover).fill_override(sc.bg)
                .border(.thin).border_color(sc.fg).border_override(sc.border).overlay_border();
        }
        badge = badge
            .child(icon_el(status_icon(options.status), sc.fg))
            .child(elements.text(badge_text).text_role(.mono).text_color(sc.fg)
            .whitespace_nowrap());
        left = left.child(badge);

        if (options.phases.len > 0) {
            left = left.child(elements.text(options.phases).text_role(.mono)
                .text_color(.faint_text).whitespace_nowrap());
        }
        try left_tree.lower(ctx, left);
        if (hdr_hit.fired()) response.action = .toggle;

        // Right cluster: metric pills + timestamp + Open transcript + chevron
        if (options.duration.len > 0) {
            try draw_metric_pill(ctx, @src(), options.duration, tokens, pixels);
        }
        if (options.tokens_short.len > 0) {
            try draw_metric_pill(ctx, @src(), options.tokens_short, tokens, pixels);
        }
        if (options.cost_short.len > 0) {
            try draw_metric_pill(ctx, @src(), options.cost_short, tokens, pixels);
        }
        if (options.diff_add > 0 or options.diff_del > 0) {
            var ds_tree = elements.open(ctx);
            defer ds_tree.close();
            const gap_px: f32 = if (pixels) 4 else 1;
            try ds_tree.lower(ctx, DiffStat.new(options.diff_add, options.diff_del, gap_px));
        }
        if (options.time.len > 0) {
            var tm_tree = elements.open(ctx);
            defer tm_tree.close();
            try tm_tree.lower(ctx, elements.text(options.time).text_role(.mono)
                .text_color(.faint_text).whitespace_nowrap());
        }
        if (options.show_open_transcript) {
            const open_id = try ctx.make_id(@src(), options.key);
            const open_hit = try element.interact(ctx, @src(), open_id, .{ .tab = null });
            var btn_tree = elements.open(ctx);
            defer btn_tree.close();
            var btn = div().with_id(open_id).hit(open_hit).tag("sa_open_transcript")
                .semantic(.button).accessible_label(options.open_label)
                .flex_row().items_center().px(.sm);
            if (pixels) {
                btn = btn.rounded(.inner)
                    .bg(.surface)
                    .fill_override(if (open_hit.hovered)
                        tokens.btn_sec_hover_bg
                    else
                        tokens.btn_sec_bg)
                    .border(.thin).border_color(.border)
                    .border_override(if (open_hit.hovered)
                        tokens.btn_sec_hover_border
                    else
                        tokens.btn_sec_border)
                    .overlay_border();
            }
            btn = btn.child(elements.text(options.open_label).text_role(.small)
                .text_color(if (open_hit.hovered) .strong else .muted).whitespace_nowrap());
            try btn_tree.lower(ctx, btn);
            if (open_hit.fired()) response.action = .open_transcript;
        }
        {
            const chev_id = try ctx.make_id(@src(), options.key);
            const chev_hit = try element.interact(ctx, @src(), chev_id, .{ .tab = null });
            var ch_tree = elements.open(ctx);
            defer ch_tree.close();
            const ch_icon: Icon = if (options.expanded) .chevron_down else .chevron_right;
            try ch_tree.lower(ctx, div().with_id(chev_id).hit(chev_hit).tag("sa_ev_toggle")
                .semantic(.button)
                .accessible_label(if (options.expanded) "Hide details" else "Show details")
                .items_center().px(.xs)
                .child(icon_el(ch_icon, if (chev_hit.hovered) .strong else .muted)));
            if (chev_hit.fired()) response.action = .toggle;
        }
    }

    // Summary row (`.sa-ev-summary`)
    if (options.summary.len > 0) {
        const sum_open = elements.open(ctx);
        var sum_box = div().at(@src()).flex_row().w(.grow)
            .h(.{ .fixed = summary_height(ctx) }).items_center().gap(.sm);
        if (pixels) {
            sum_box = sum_box.px(.md)
                .border(.thin).border_color(.border).border_override(tokens.border_soft)
                .border_sides(.{ .top = true, .left = false, .right = false, .bottom = false })
                .overlay_border();
        }
        const sum_tree = try sum_open.begin_and_close(ctx, sum_box);
        defer sum_tree.end(ctx);

        var st_tree = elements.open(ctx);
        defer st_tree.close();
        try st_tree.lower(ctx, div().at(@src()).w(.grow).overflow_x_hidden()
            .child(elements.text(options.summary).text_role(.ui).text_color(.text)
            .whitespace_nowrap()));

        const det_id = try ctx.make_id(@src(), options.key);
        const det_hit = try element.interact(ctx, @src(), det_id, .{ .tab = null });
        const det_label = if (options.expanded) "Less ▴" else "Details ▾";
        try st_tree.lower(ctx, div().with_id(det_id).hit(det_hit).tag("sa_ev_details")
            .semantic(.button).accessible_label(det_label).px(.xs).rounded(.inner)
            .bg(if (det_hit.hovered) .hover else .none)
            .child(elements.text(det_label).text_role(.small)
            .text_color(if (det_hit.hovered) .strong else .muted).whitespace_nowrap()));
        if (det_hit.fired()) response.action = .toggle;
    }

    // Expandable body (`.sa-ev-body`: KV cells, findings, next step)
    if (options.expanded) {
        const has_kv = options.run_id.len > 0 or options.revision.len > 0 or
            options.tokens_short.len > 0 or options.cost_short.len > 0;
        if (has_kv or options.findings.len > 0 or options.next_step.len > 0) {
            const body_open = elements.open(ctx);
            var body_box = div().at(@src()).flex_col().w(.grow).gap(.sm);
            if (pixels) {
                body_box = body_box.px(.md).py(.sm).bg(.background).fill_override(tokens.canvas)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = true, .left = false, .right = false, .bottom = false })
                    .overlay_border();
            }
            const body_tree = try body_open.begin_and_close(ctx, body_box);
            defer body_tree.end(ctx);

            if (has_kv) {
                const kv_open = elements.open(ctx);
                const kv_tree = try kv_open.begin_and_close(
                    ctx,
                    div().at(@src()).flex_row().w(.grow)
                        .h(.{ .fixed = kv_row_height(ctx) }).gap(.sm),
                );
                defer kv_tree.end(ctx);
                const run_val = if (options.run_id.len > 0) options.run_id else "—";
                const rev_val = if (options.revision.len > 0) options.revision else "—";
                const tok_val = if (options.tokens_short.len > 0) options.tokens_short else "—";
                const cost_val = if (options.cost_short.len > 0) options.cost_short else "—";
                try draw_kv_cell(ctx, @src(), "RUN ID", run_val, tokens, pixels);
                try draw_kv_cell(ctx, @src(), "REVISION", rev_val, tokens, pixels);
                try draw_kv_cell(ctx, @src(), "TOKENS", tok_val, tokens, pixels);
                try draw_kv_cell(ctx, @src(), "COST", cost_val, tokens, pixels);
            }

            for (options.findings, 0..) |finding, fi| {
                const f_open = elements.open(ctx);
                var f_row = div().at(@src()).key(fi).flex_row().w(.grow)
                    .h(.{ .fixed = finding_row_height(ctx) }).items_center().gap(.sm);
                if (pixels) {
                    f_row = f_row.px(.sm).rounded(.round)
                        .bg(.bubble).fill_override(tokens.surface_2)
                        .border(.thin).border_color(.border).border_override(tokens.border_soft)
                        .overlay_border();
                }
                const f_tree = try f_open.begin_and_close(ctx, f_row);
                defer f_tree.end(ctx);

                if (finding.cite.len > 0) {
                    const cite_id = try ctx.make_id(@src(), .{ .number = fi });
                    const cite_hit = try element.interact(ctx, @src(), cite_id, .{ .tab = null });
                    var ctree = elements.open(ctx);
                    defer ctree.close();
                    var cite_chip = div().with_id(cite_id).hit(cite_hit).tag("sa_ev_cite")
                        .semantic(.button).accessible_label(finding.cite).px(.xs);
                    if (pixels) {
                        cite_chip = cite_chip.rounded(.inner).bg(.hover)
                            .fill_override(if (cite_hit.hovered)
                            tokens.accent_soft
                        else
                            tokens.surface);
                    }
                    cite_chip = cite_chip.child(elements.text(finding.cite).text_role(.mono)
                        .text_color(if (cite_hit.hovered) .strong else .accent_text)
                        .whitespace_nowrap());
                    try ctree.lower(ctx, cite_chip);
                    if (cite_hit.fired()) {
                        response = .{ .action = .cite, .cite_index = @intCast(fi) };
                    }
                }
                var ttree = elements.open(ctx);
                defer ttree.close();
                try ttree.lower(ctx, div().at(@src()).w(.grow).overflow_x_hidden()
                    .child(elements.text(finding.text).text_role(.small).text_color(.text)
                    .whitespace_nowrap()));
            }

            if (options.next_step.len > 0) {
                var ntree = elements.open(ctx);
                defer ntree.close();
                try ntree.lower(ctx, div().at(@src()).flex_row().w(.grow)
                    .h(.{ .fixed = if (pixels) ctx.metrics.line else 1 })
                    .gap(.xs).items_center().overflow_x_hidden()
                    .child(elements.text("Next:").text_role(.small)
                        .text_color(.strong).whitespace_nowrap())
                    .child(elements.text(options.next_step).text_role(.small).text_color(.muted)
                    .whitespace_nowrap()));
            }
        }
    }

    return response;
}

fn draw_metric_pill(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    text: []const u8,
    tokens: themes.SemanticTokens,
    pixels: bool,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    var pill = div().at(src).flex_row().items_center().px(.xs);
    if (pixels) {
        pill = pill.rounded(.inner).bg(.background).fill_override(tokens.canvas)
            .border(.thin).border_color(.border).border_override(tokens.border_soft)
            .overlay_border();
    }
    pill = pill.child(elements.text(text).text_role(.mono).text_color(.muted).whitespace_nowrap());
    try tree.lower(ctx, pill);
}

fn draw_kv_cell(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    label: []const u8,
    val: []const u8,
    tokens: themes.SemanticTokens,
    pixels: bool,
) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    var cell = div().at(src).flex_col().w(.grow).overflow_x_hidden();
    if (pixels) {
        cell = cell.px(.sm).py(.xs).rounded(.round)
            .bg(.bubble).fill_override(tokens.surface_2)
            .border(.thin).border_color(.border).border_override(tokens.border_soft)
            .overlay_border();
    }
    cell = cell
        .child(elements.text(label).text_role(.small).text_color(.faint_text).whitespace_nowrap())
        .child(elements.text(val).text_role(.mono).text_color(.strong).whitespace_nowrap());
    try tree.lower(ctx, cell);
}

/// Reusable 3px semantic left accent strip (`.sa-ev-card` / `.inbox-card`).
pub fn accent_strip(rgba: command.Rgba) elements.Element {
    return div().w(.{ .fixed = 3 }).h(.grow).bg(.accent).fill_override(rgba);
}
