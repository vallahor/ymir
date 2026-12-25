//! Workbench v2 Incoming Agent / Coordinator Dispatch Card (`.inbox-card`, HTML 349-397).
//! Renders a 3px left-accented card with sender role badge, optional commit/branch chips,
//! foldable message body, and quick Reply / Ack / Expand actions.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const themes = @import("ymui").themes;

const Context = context.Context;
const Error = context.Error;
const ColorToken = command.ColorToken;
const Icon = command.Icon;
const Key = id_file.Key;
const div = elements.div;

pub const Kind = enum(u8) {
    rework,
    dispatch,
    peer,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "agent_inbox_card",
    from: []const u8 = "Coordinator",
    kind: Kind = .dispatch,
    badge: []const u8 = "",
    commit: []const u8 = "",
    branch: []const u8 = "",
    time: []const u8 = "",
    body: []const u8 = "",
    expanded: bool = false,
    folded_preview_lines: u32 = 5,
    show_actions: bool = true,
    width: f32 = 0,
};

pub const Action = enum(u8) {
    none,
    toggle,
    copy,
    reply,
    ack,
};

fn role_icon(kind: Kind) Icon {
    return switch (kind) {
        .peer => .bot,
        .dispatch => .layers_2,
        .rework => .search,
    };
}

fn badge_icon(kind: Kind) Icon {
    return switch (kind) {
        .rework => .triangle_alert,
        .dispatch => .send,
        .peer => .message_square,
    };
}

fn kind_palette(tokens: themes.SemanticTokens, kind: Kind) struct {
    accent: command.Rgba,
    pill_bg: command.Rgba,
    pill_border: command.Rgba,
    fg: ColorToken,
} {
    return switch (kind) {
        .rework => .{
            .accent = tokens.tool,
            .pill_bg = tokens.badge_warn_bg,
            .pill_border = tokens.badge_warn_border,
            .fg = .tool,
        },
        .dispatch => .{
            .accent = tokens.accent,
            .pill_bg = tokens.badge_accent_bg,
            .pill_border = tokens.badge_accent_border,
            .fg = .accent_text,
        },
        .peer => .{
            .accent = tokens.purple,
            .pill_bg = tokens.purple_soft,
            .pill_border = tokens.purple,
            .fg = .accent_text,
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

fn is_blank_line(ln: []const u8) bool {
    return std.mem.trim(u8, ln, " \t\r").len == 0;
}

/// Counts non-empty lines in `text` (bounded to avoid unbounded work).
pub fn count_lines(text: []const u8) u32 {
    if (text.len == 0) return 0;
    var count: u32 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |ln| {
        if (!is_blank_line(ln)) count += 1;
        if (count >= 1024) break;
    }
    return count;
}

fn hdr_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 1;
    return ctx.metrics.line + @as(f32, @floatFromInt(ctx.metrics.space(.sm) * 2));
}

fn foot_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 1;
    return ctx.metrics.line + @as(f32, @floatFromInt(ctx.metrics.space(.xs) * 2));
}

/// Exact rendered height of `AgentInboxCard.show` for zero-drift timeline virtualization.
pub fn measure_height(ctx: *const Context, options: Options) f32 {
    const pixels = ctx.metrics.unit == .pixel;
    const line_count = count_lines(options.body);
    const is_long = line_count > options.folded_preview_lines or options.body.len > 340;
    const folded = is_long and !options.expanded;
    var total: f32 = hdr_height(ctx);
    if (line_count > 0) {
        const max_shown: u32 = if (folded) options.folded_preview_lines else 64;
        const shown: u32 = @min(line_count, max_shown);
        const pad_y: f32 = if (pixels) @floatFromInt(ctx.metrics.space(.sm) * 2) else 0;
        const gap_y: f32 = if (pixels) ctx.metrics.gap(.xs) else 0;
        const line_h: f32 = if (pixels) ctx.metrics.line else 1;
        total += pad_y + @as(f32, @floatFromInt(shown)) * line_h +
            (if (shown > 1) @as(f32, @floatFromInt(shown - 1)) * gap_y else 0);
    }
    if (options.show_actions or is_long) {
        total += foot_height(ctx);
    }
    return total;
}

/// Renders one Workbench v2 AgentInboxCard (`HTML 349-397, 8399-8450`) and returns any action.
pub fn show(
    ctx: *Context,
    src: std.lang.SourceLocation,
    options: Options,
) Error!Action {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const pixels = ctx.metrics.unit == .pixel;
    const pal = kind_palette(tokens, options.kind);
    const line_count = count_lines(options.body);
    const is_long = line_count > options.folded_preview_lines or options.body.len > 340;
    const folded = is_long and !options.expanded;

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

    var action: Action = .none;

    if (pixels) {
        var strip_tree = elements.open(ctx);
        defer strip_tree.close();
        try strip_tree.lower(ctx, div().at(@src()).w(.{ .fixed = 3 }).h(.grow)
            .bg(.accent).fill_override(pal.accent));
    }

    const col_open = elements.open(ctx);
    const col_tree = try col_open.begin_and_close(
        ctx,
        div().at(@src()).flex_col().w(.grow).overflow_x_hidden(),
    );
    defer col_tree.end(ctx);

    // Header (`.inbox-hdr`)
    {
        const hdr_open = elements.open(ctx);
        var hdr = div().at(@src()).flex_row().w(.grow)
            .h(.{ .fixed = hdr_height(ctx) }).items_center().gap(.sm);
        if (pixels) {
            hdr = hdr.px(.md).bg(.surface).fill_override(tokens.surface)
                .border(.thin).border_color(.border).border_override(tokens.border_soft)
                .border_sides(.{ .top = false, .left = false, .right = false, .bottom = true })
                .overlay_border();
        }
        const hdr_tree = try hdr_open.begin_and_close(ctx, hdr);
        defer hdr_tree.end(ctx);

        var left_tree = elements.open(ctx);
        defer left_tree.close();
        var left = div().at(@src()).flex_row().w(.grow).items_center().gap(.sm).overflow_x_hidden()
            .child(icon_el(role_icon(options.kind), pal.fg))
            .child(elements.text(options.from).text_role(.bold).text_color(.strong)
            .whitespace_nowrap());

        if (options.badge.len > 0) {
            var pill = div().at(@src()).flex_row().items_center().gap(.xs).px(.sm);
            if (pixels) {
                pill = pill.rounded(.pill).bg(.hover).fill_override(pal.pill_bg)
                    .border(.thin).border_color(pal.fg).border_override(pal.pill_border)
                    .overlay_border();
            }
            pill = pill
                .child(icon_el(badge_icon(options.kind), pal.fg))
                .child(elements.text(options.badge).text_role(.mono).text_color(pal.fg)
                .whitespace_nowrap());
            left = left.child(pill);
        }
        if (options.commit.len > 0) left = left.child(meta_chip(1, options.commit, tokens, pixels));
        if (options.branch.len > 0) left = left.child(meta_chip(2, options.branch, tokens, pixels));
        try left_tree.lower(ctx, left);

        if (options.time.len > 0) {
            var tm_tree = elements.open(ctx);
            defer tm_tree.close();
            try tm_tree.lower(ctx, elements.text(options.time).text_role(.mono)
                .text_color(.faint_text).whitespace_nowrap());
        }

        const copy_id = try ctx.make_id(@src(), options.key);
        const copy_hit = try element.interact(ctx, @src(), copy_id, .{ .tab = null });
        {
            var ctree = elements.open(ctx);
            defer ctree.close();
            try ctree.lower(ctx, div().with_id(copy_id).hit(copy_hit).tag("inbox_copy")
                .semantic(.button).accessible_label("Copy message").px(.xs).rounded(.inner)
                .bg(if (copy_hit.hovered) .hover else .none)
                .child(icon_el(.copy, if (copy_hit.hovered) .strong else .muted)));
            if (copy_hit.fired()) action = .copy;
        }

        if (is_long) {
            const exp_id = try ctx.make_id(@src(), options.key);
            const exp_hit = try element.interact(ctx, @src(), exp_id, .{ .tab = null });
            var etree = elements.open(ctx);
            defer etree.close();
            const ch: Icon = if (options.expanded) .chevron_down else .chevron_right;
            try etree.lower(ctx, div().with_id(exp_id).hit(exp_hit).tag("inbox_toggle")
                .semantic(.button).accessible_label(if (options.expanded) "Collapse" else "Expand")
                .px(.xs).rounded(.inner)
                .bg(if (exp_hit.hovered) .hover else .none)
                .child(icon_el(ch, if (exp_hit.hovered) .strong else .muted)));
            if (exp_hit.fired()) action = .toggle;
        }
    }

    // Message body (`.inbox-body-wrap`)
    if (line_count > 0) {
        const body_open = elements.open(ctx);
        var body_box = div().at(@src()).flex_col().w(.grow).gap(.xs);
        if (pixels) body_box = body_box.px(.md).py(.sm);
        const body_tree = try body_open.begin_and_close(ctx, body_box);
        defer body_tree.end(ctx);

        const max_shown: u32 = if (folded) options.folded_preview_lines else 64;
        var shown: u32 = 0;
        var it = std.mem.splitScalar(u8, options.body, '\n');
        while (it.next()) |raw_ln| {
            if (is_blank_line(raw_ln)) continue;
            const trimmed = std.mem.trimEnd(u8, raw_ln, "\r");
            if (shown >= max_shown) break;
            var ltree = elements.open(ctx);
            defer ltree.close();
            try ltree.lower(ctx, div().at(@src()).key(shown).w(.grow)
                .h(.{ .fixed = if (pixels) ctx.metrics.line else 1 })
                .items_center().overflow_x_hidden()
                .child(elements.text(trimmed).text_role(.ui).text_color(.text)
                .whitespace_nowrap()));
            shown += 1;
        }
    }

    // Footer (`.inbox-foot`: line count meta + quick Reply / Ack / Expand)
    if (options.show_actions or is_long) {
        const foot_open = elements.open(ctx);
        var foot = div().at(@src()).flex_row().w(.grow)
            .h(.{ .fixed = foot_height(ctx) }).items_center().gap(.sm);
        if (pixels) {
            foot = foot.px(.md).bg(.surface).fill_override(tokens.surface)
                .border(.thin).border_color(.border).border_override(tokens.border_soft)
                .border_sides(.{ .top = true, .left = false, .right = false, .bottom = false })
                .overlay_border();
        }
        const foot_tree = try foot_open.begin_and_close(ctx, foot);
        defer foot_tree.end(ctx);

        var meta_buf: [32]u8 = undefined;
        const meta_text = std.mem.print(&meta_buf, "{d} lines", .{line_count}) catch "";
        var mtree = elements.open(ctx);
        defer mtree.close();
        try mtree.lower(ctx, div().at(@src()).w(.grow).overflow_x_hidden()
            .child(elements.text(meta_text).text_role(.mono).text_color(.faint_text)
            .whitespace_nowrap()));

        if (options.show_actions) {
            if (try draw_foot_btn(
                ctx,
                @src(),
                options.key,
                "inbox_reply",
                "Reply",
                .accent_text,
                pixels,
                tokens,
            )) {
                action = .reply;
            }
            if (try draw_foot_btn(
                ctx,
                @src(),
                options.key,
                "inbox_ack",
                "Ack",
                .muted,
                pixels,
                tokens,
            )) {
                action = .ack;
            }
        }
        if (is_long) {
            const lbl = if (options.expanded) "Collapse ▴" else "Expand full message ▾";
            if (try draw_foot_btn(
                ctx,
                @src(),
                options.key,
                "inbox_expand",
                lbl,
                .accent_text,
                pixels,
                tokens,
            )) {
                action = .toggle;
            }
        }
    }

    return action;
}

fn meta_chip(
    chip_key: usize,
    text: []const u8,
    tokens: themes.SemanticTokens,
    pixels: bool,
) elements.Element {
    var chip = div().at(@src()).key(chip_key).flex_row().items_center().px(.xs);
    if (pixels) {
        chip = chip.rounded(.inner).bg(.background).fill_override(tokens.canvas)
            .border(.thin).border_color(.border).border_override(tokens.border_soft)
            .overlay_border();
    }
    return chip.child(elements.text(text).text_role(.mono).text_color(.faint_text)
        .whitespace_nowrap());
}

fn draw_foot_btn(
    ctx: *Context,
    src: std.lang.SourceLocation,
    key: Key,
    tag: []const u8,
    label: []const u8,
    fg: ColorToken,
    pixels: bool,
    tokens: themes.SemanticTokens,
) Error!bool {
    const id = try ctx.make_id(src, key);
    const hit = try element.interact(ctx, src, id, .{ .tab = null });
    var tree = elements.open(ctx);
    defer tree.close();
    var btn = div().with_id(id).hit(hit).tag(tag).semantic(.button)
        .accessible_label(label).px(.sm);
    if (pixels) {
        btn = btn.rounded(.inner).bg(if (hit.hovered) .hover else .none);
        if (hit.hovered) btn = btn.fill_override(tokens.hover);
    }
    btn = btn.child(elements.text(label).text_role(.small)
        .text_color(if (hit.hovered) .strong else fg).whitespace_nowrap());
    try tree.lower(ctx, btn);
    return hit.fired();
}
