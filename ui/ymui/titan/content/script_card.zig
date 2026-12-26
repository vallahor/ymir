//! Workbench v2 Codemode card primitives (`.cm-card`, `.cm-hdr`, `.cm-code`, `.cm-sec-hdr`,
//! `.cm-inline-diff`, `.cm-out-kv`, `.cm-out-trace`): one cohesive rounded card surface with
//! semantic Targino / Titan tokens and zero per-screen color literals.

const std = @import("std");
const command = @import("ymui").command;
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const themes = @import("ymui").themes;
const layer = @import("ymui").layer;

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const ColorToken = command.ColorToken;
const div = elements.div;

pub const Scope = struct {
    tree: elements.Tree,

    pub fn end(self: Scope, ctx: *Context) void {
        self.tree.end(ctx);
    }
};

pub const ValueTone = enum {
    plain,
    ok,
    err,
    warn,
    number,
    link,
};

fn card_border(tokens: *const themes.SemanticTokens, failure: bool) command.Rgba {
    return if (failure) themes.mix(tokens.border, tokens.danger, 30) else tokens.border;
}

/// Opens the Workbench v2 `.cm-hdr` bar (`surface_2` fill, `border` / muted error frame,
/// `border_soft` bottom hairline when `has_body` is true).
pub fn begin_header(
    ctx: *Context,
    comptime src: std.builtin.SourceLocation,
    failure: bool,
    has_body: bool,
) Error!Scope {
    const open = elements.open(ctx);
    const tokens = themes.tokens_of(&ctx.options.theme);
    const border_tok: ColorToken = if (failure) .danger else .border;
    const border_rgba = card_border(&tokens, failure);
    var box = div().at(src).tag("script_head").flex_row().w(.grow).h(.grow)
        .px(.md).gap(.sm).items_center()
        .rounded(.card)
        .bg(.bubble).fill_override(tokens.surface_2)
        .border(.thin).border_color(border_tok).border_override(border_rgba)
        .border_sides(.{ .top = true, .left = true, .right = true, .bottom = true })
        .overlay_border();
    if (has_body) {
        box = box.square_bottom();
    }
    return .{ .tree = try open.begin_and_close(ctx, box) };
}

/// Opens the flush `.cm-code` body directly under `.cm-hdr` with continuous left/right borders
/// and no inner nested fence border.
pub fn begin_code_body(
    ctx: *Context,
    id: Id,
    width: f32,
    failure: bool,
    is_last: bool,
) Error!Scope {
    const open = elements.open(ctx);
    const tokens = themes.tokens_of(&ctx.options.theme);
    const border_tok: ColorToken = if (failure) .danger else .border;
    const border_rgba = card_border(&tokens, failure);
    const box = div().with_id(id).tag("markdown_fence").flex_col()
        .bg(.code)
        .w(if (width > 0) .{ .fixed = width } else .{ .percent = 1 })
        .overflow_x_hidden()
        .border(.thin).border_color(border_tok).border_override(border_rgba)
        .border_sides(.{ .top = false, .left = true, .right = true, .bottom = is_last })
        .overlay_border();
    return .{ .tree = try open.begin_and_close(ctx, box) };
}

/// Opens a full-width `.cm-sec-hdr` / `.cm-sec-hdr-bar` section divider bar inside `.cm-card`
/// (`Executed calls (N)`, `Output ✓ ok`).
pub fn begin_section_bar(
    ctx: *Context,
    comptime src: std.builtin.SourceLocation,
    failure: bool,
    is_last: bool,
) Error!Scope {
    const open = elements.open(ctx);
    const tokens = themes.tokens_of(&ctx.options.theme);
    const border_tok: ColorToken = if (failure) .danger else .border;
    const border_rgba = card_border(&tokens, failure);
    const box = div().at(src).flex_row().w(.grow).h(.grow)
        .px(.md).gap(.sm).items_center()
        .bg(.surface).fill_override(tokens.surface_2)
        .border(.thin).border_color(border_tok).border_override(border_rgba)
        .border_sides(.{ .top = true, .left = true, .right = true, .bottom = is_last })
        .overlay_border();
    return .{ .tree = try open.begin_and_close(ctx, box) };
}

/// Opens the flush `.cm-output` / structured output area inside `.cm-card`.
pub fn begin_output_body(
    ctx: *Context,
    id: Id,
    width: f32,
    failure: bool,
    is_last: bool,
) Error!Scope {
    const open = elements.open(ctx);
    const tokens = themes.tokens_of(&ctx.options.theme);
    const border_tok: ColorToken = if (failure) .danger else .border;
    const border_rgba = card_border(&tokens, failure);
    const box = div().with_id(id).tag("tool_output").flex_col()
        .bg(.surface).fill_override(tokens.surface)
        .w(if (width > 0) .{ .fixed = width } else .{ .percent = 1 })
        .overflow_x_hidden()
        .border(.thin).border_color(border_tok).border_override(border_rgba)
        .border_sides(.{ .top = false, .left = true, .right = true, .bottom = is_last })
        .overlay_border();
    return .{ .tree = try open.begin_and_close(ctx, box) };
}

/// Opens a nested rounded `.cm-inline-diff` preview card inside `Executed calls`.
pub fn begin_inline_diff(ctx: *Context, id: Id, width: f32) Error!Scope {
    const open = elements.open(ctx);
    const tokens = themes.tokens_of(&ctx.options.theme);
    const box = div().with_id(id).tag("cm_inline_diff").flex_col()
        .bg(.code).rounded(.group)
        .w(if (width > 0) .{ .fixed = width } else .{ .percent = 1 })
        .overflow_x_hidden()
        .border(.thin).border_color(.border).border_override(tokens.border_soft)
        .overlay_border();
    return .{ .tree = try open.begin_and_close(ctx, box) };
}

/// Opens the inner `.cm-out-trace` dark card for `trace[] / net / verified` receipts.
pub fn begin_trace_box(ctx: *Context, id: Id, width: f32) Error!Scope {
    const open = elements.open(ctx);
    const tokens = themes.tokens_of(&ctx.options.theme);
    const box = div().with_id(id).tag("cm_out_trace").flex_col()
        .bg(.code).rounded(.card)
        .w(if (width > 0) .{ .fixed = width } else .{ .percent = 1 })
        .overflow_x_hidden()
        .border(.thin).border_color(.border).border_override(tokens.border_soft)
        .overlay_border();
    return .{ .tree = try open.begin_and_close(ctx, box) };
}

/// Horizontal padding and internal key-value gap of `draw_kv_pill` for zero-drift wrap math.
pub fn kv_pill_extra(ctx: *const Context) f32 {
    return @as(f32, @floatFromInt(ctx.metrics.space(.md) * 2)) + ctx.metrics.px(6, 1);
}

/// Draws a single scalar KV pill (`[ok ✓ true]`, `[edits 1]`, `[check_ms 115]`).
pub fn draw_kv_pill(
    ctx: *Context,
    idx: usize,
    key_text: []const u8,
    val_text: []const u8,
    tone: ValueTone,
) Error!void {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const val_color: ColorToken = switch (tone) {
        .plain => .strong,
        .ok => .success,
        .err => .danger,
        .warn => .tool,
        .number => .accent,
        .link => .accent_text,
    };
    const kv_gap = ctx.metrics.px(6, 1);
    var tree = elements.open(ctx);
    defer tree.close();
    const pill = div().at(@src()).key(idx).flex_row().items_center().px(.md).py(.xs)
        .rounded(.round).bg(.surface).fill_override(tokens.surface_2)
        .border(.thin).border_color(.border).border_override(tokens.border_soft)
        .overlay_border()
        .child(elements.text(key_text).text_role(.mono).text_color(.muted)
            .whitespace_nowrap())
        .child(div().w(.{ .fixed = kv_gap }))
        .child(elements.text(val_text).text_role(.mono).text_color(val_color)
        .whitespace_nowrap());
    try tree.lower(ctx, pill);
}

/// Draws a semantic outcome pill (`[✓ ok]` green or `[✕ err]` red) inside the trace card.
pub fn draw_trace_badge(ctx: *Context, ok: bool, label: []const u8) Error!void {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const fg: ColorToken = if (ok) .success else .danger;
    const fill = if (ok) tokens.badge_success_bg else tokens.badge_danger_bg;
    const border_rgba = if (ok) tokens.badge_success_border else tokens.badge_danger_border;
    const fg_rgba = if (ok) tokens.badge_success_fg else tokens.badge_danger_fg;
    var tree = elements.open(ctx);
    defer tree.close();
    const pill = div().at(@src()).flex_row().items_center().px(.sm).rounded(.inner)
        .bg(.hover).fill_override(fill)
        .border(.thin).border_color(fg).border_override(border_rgba)
        .overlay_border()
        .child(elements.text(label).text_role(.mono).text_color(fg).ink(fg_rgba)
        .whitespace_nowrap());
    try tree.lower(ctx, pill);
}

pub const ModeClick = struct {
    structured: bool = false,
    raw: bool = false,
};

/// Draws the `[Structured | Raw fx2]` segmented pill switch in the Codemode Output header bar.
pub fn draw_mode_switch(
    ctx: *Context,
    id_structured: Id,
    id_raw: Id,
    is_raw: bool,
) Error!ModeClick {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const hit_s = try element.interact(ctx, @src(), id_structured, .{ .tab = null });
    const hit_r = try element.interact(ctx, @src(), id_raw, .{ .tab = null });

    const s_fg: ColorToken = if (!is_raw) .strong else if (hit_s.hovered) .text else .muted;
    const r_fg: ColorToken = if (is_raw) .strong else if (hit_r.hovered) .text else .muted;

    var s_btn = div().with_id(id_structured).tag("cm_mode_structured").semantic(.button)
        .accessible_label("Structured output").px(.sm).py(.xs).rounded(.inner).items_center()
        .child(elements.text("Structured").text_role(.small).text_color(s_fg).whitespace_nowrap());
    if (!is_raw) {
        s_btn = s_btn.bg(.selection).fill_override(tokens.surface_2);
    } else if (hit_s.hovered) {
        s_btn = s_btn.bg(.hover);
    }

    var r_btn = div().with_id(id_raw).tag("cm_mode_raw").semantic(.button)
        .accessible_label("Raw fx2 output").px(.sm).py(.xs).rounded(.inner).items_center()
        .child(elements.text("Raw fx2").text_role(.small).text_color(r_fg).whitespace_nowrap());
    if (is_raw) {
        r_btn = r_btn.bg(.selection).fill_override(tokens.surface_2);
    } else if (hit_r.hovered) {
        r_btn = r_btn.bg(.hover);
    }

    var tree = elements.open(ctx);
    defer tree.close();
    const wrap = div().at(@src()).flex_row().items_center().gap(.xs)
        .rounded(.round).bg(.code)
        .border(.thin).border_color(.border).border_override(tokens.border_soft)
        .overlay_border()
        .child(s_btn)
        .child(r_btn);
    try tree.lower(ctx, wrap);
    return .{ .structured = hit_s.clicked, .raw = hit_r.clicked };
}

/// Draws a compact language badge (`zig`, `lua`, `zon`) inside inline diff and code headers.
pub fn draw_lang_badge(ctx: *Context, lang: []const u8) Error!void {
    const tokens = themes.tokens_of(&ctx.options.theme);
    var tree = elements.open(ctx);
    defer tree.close();
    const pill = div().at(@src()).flex_row().items_center().px(.sm).rounded(.inner)
        .bg(.code).fill_override(tokens.code)
        .border(.thin).border_color(.border).border_override(tokens.border_soft)
        .overlay_border()
        .child(elements.text(lang).text_role(.mono).text_color(.muted)
        .whitespace_nowrap());
    try tree.lower(ctx, pill);
}

pub const BulkBarAction = enum(u8) {
    none,
    toggle_all,
    open_dock,
};

pub const BulkFileAction = enum(u8) {
    none,
    toggle,
    open_file,
};

/// Exact Targino Lua syntax token roles (HTML 1933-2030 / `ui/ymui/themes.zig:1150-1187`).
pub const LuaToken = enum(u8) {
    plain,
    keyword,
    function,
    type_name,
    macro,
    string,
    number,
    property,
    comment,
};

/// Returns the exact Targino Dark / Light RGBA color for a Lua syntax token (HTML 1933-2030).
pub fn lua_token_rgba(theme: *const command.Theme, token: LuaToken) command.Rgba {
    const dark = theme.tone == .dark;
    return switch (token) {
        .plain => theme.rgba(.text),
        .keyword => if (dark) comptime themes.hex("#a1495c") else comptime themes.hex("#7c3aed"),
        .function => if (dark) comptime themes.hex("#c58d5d") else comptime themes.hex("#9a5b25"),
        .type_name => if (dark) comptime themes.hex("#8f5e7b") else comptime themes.hex("#6d28d9"),
        .macro => if (dark) comptime themes.hex("#9b668f") else comptime themes.hex("#7c3aed"),
        .string => if (dark) comptime themes.hex("#b16d8a") else comptime themes.hex("#2e7d32"),
        .number => if (dark) comptime themes.hex("#d16d8a") else comptime themes.hex("#c2410c"),
        .property => if (dark) comptime themes.hex("#926c83") else comptime themes.hex("#0369a1"),
        .comment => if (dark) comptime themes.hex("#5b725b") else comptime themes.hex("#64748b"),
    };
}

/// Maps a tree-sitter `CodeRole` to a Workbench v2 `LuaToken` role.
pub fn lua_token_for_role(role: command.CodeRole) LuaToken {
    return switch (role) {
        .none, .plain, .parameter, .parameter_reference, .text_literal => .plain,
        .keyword, .keyword_control, .keyword_import, .keyword_operator => .keyword,
        .keyword_directive, .tag => .keyword,
        .function, .tag_tsx => .function,
        .type, .namespace, .module, .variable_builtin => .type_name,
        .function_macro, .constant_builtin, .lifetime => .macro,
        .string, .string_escape, .string_special, .text_uri => .string,
        .number, .boolean => .number,
        .property, .attribute, .constant, .macro, .tag_attribute, .label => .property,
        .comment, .todo, .debug, .punctuation, .punct_bracket => .comment,
        .punct_delimiter, .punct_special, .operator, .tag_delimiter => .comment,
    };
}

/// Fixed height of `.cm-bulk-bar` for zero-drift timeline virtualization.
pub fn bulk_bar_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 1;
    return ctx.metrics.line + @as(f32, @floatFromInt(ctx.metrics.space(.xs) * 2));
}

/// Fixed height of one `.cm-bulk-file-hdr` row for zero-drift timeline virtualization.
pub fn bulk_file_header_height(ctx: *const Context) f32 {
    if (ctx.metrics.unit != .pixel) return 1;
    return ctx.metrics.line + @as(f32, @floatFromInt(ctx.metrics.space(.xs) * 2));
}

/// Opens the `.cm-bulk-diffs` container for multi-file edit/refactor calls (`HTML 14988-15036`).
pub fn begin_bulk_diffs(ctx: *Context, id: Id, width: f32) Error!Scope {
    const open = elements.open(ctx);
    const tokens = themes.tokens_of(&ctx.options.theme);
    const box = div().with_id(id).tag("cm_bulk_diffs").flex_col()
        .bg(.surface).fill_override(tokens.surface).rounded(.card)
        .w(if (width > 0) .{ .fixed = width } else .{ .percent = 1 })
        .overflow_x_hidden()
        .border(.thin).border_color(.border).border_override(tokens.border_soft)
        .overlay_border();
    return .{ .tree = try open.begin_and_close(ctx, box) };
}

/// Draws the `.cm-bulk-bar` header (`N files modified · +add -del`, expand, open diff).
pub fn draw_bulk_bar(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    file_count: u32,
    total_add: u32,
    total_del: u32,
    all_open: bool,
) Error!BulkBarAction {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const pixels = ctx.metrics.unit == .pixel;

    const bar_open = elements.open(ctx);
    var bar = div().at(src).tag("cm_bulk_bar").flex_row().w(.grow)
        .h(.{ .fixed = bulk_bar_height(ctx) }).items_center().gap(.sm);
    if (pixels) {
        bar = bar.px(.sm).bg(.bubble).fill_override(tokens.surface_2)
            .border(.thin).border_color(.border).border_override(tokens.border_soft)
            .border_sides(.{ .top = false, .left = false, .right = false, .bottom = true })
            .overlay_border();
    }
    const bar_tree = try bar_open.begin_and_close(ctx, bar);
    defer bar_tree.end(ctx);

    var title_buf: [48]u8 = undefined;
    const title = std.mem.print(&title_buf, "{d} files modified", .{
        file_count,
    }) catch "files modified";
    var add_buf: [20]u8 = undefined;
    const add_txt = std.mem.print(&add_buf, "+{d}", .{total_add}) catch "+0";
    var del_buf: [20]u8 = undefined;
    const del_txt = std.mem.print(&del_buf, "-{d}", .{total_del}) catch "-0";

    var ltree = elements.open(ctx);
    defer ltree.close();
    try ltree.lower(ctx, div().at(@src()).flex_row().w(.grow).items_center().gap(.xs)
        .overflow_x_hidden()
        .child(elements.text(title).text_role(.bold).text_color(.strong).whitespace_nowrap())
        .child(elements.text("·").text_role(.mono).text_color(.faint_text).whitespace_nowrap())
        .child(elements.text(add_txt).text_role(.mono).text_color(.success).whitespace_nowrap())
        .child(elements.text(del_txt).text_role(.mono).text_color(.danger).whitespace_nowrap()));

    var action: BulkBarAction = .none;

    var exp_buf: [32]u8 = undefined;
    const exp_lbl = if (all_open)
        "▾ Collapse all"
    else
        std.mem.print(&exp_buf, "▸ Expand all ({d})", .{file_count}) catch "▸ Expand all";
    const exp_id = try ctx.make_id(@src(), .none);
    const exp_hit = try element.interact(ctx, @src(), exp_id, .{ .tab = null });
    {
        var etree = elements.open(ctx);
        defer etree.close();
        var btn = div().with_id(exp_id).hit(exp_hit).tag("cm_bulk_expand_all")
            .semantic(.button).accessible_label(exp_lbl).px(.sm);
        if (pixels) {
            btn = btn.rounded(.inner).bg(.surface)
                .fill_override(if (exp_hit.hovered) tokens.hover else tokens.surface)
                .border(.thin).border_color(.border).border_override(tokens.border_soft)
                .overlay_border();
        }
        btn = btn.child(elements.text(exp_lbl).text_role(.small)
            .text_color(if (exp_hit.hovered) .strong else .muted).whitespace_nowrap());
        try etree.lower(ctx, btn);
        if (exp_hit.fired()) action = .toggle_all;
    }

    const dock_id = try ctx.make_id(@src(), .none);
    const dock_hit = try element.interact(ctx, @src(), dock_id, .{ .tab = null });
    {
        var dtree = elements.open(ctx);
        defer dtree.close();
        var btn = div().with_id(dock_id).hit(dock_hit).tag("cm_bulk_open_dock")
            .semantic(.button).accessible_label("Open Diff Dock ↗").px(.sm);
        if (pixels) {
            btn = btn.rounded(.inner).bg(.surface)
                .fill_override(if (dock_hit.hovered) tokens.hover else tokens.surface)
                .border(.thin).border_color(.border).border_override(tokens.border_soft)
                .overlay_border();
        }
        btn = btn.child(elements.text("Open Diff Dock ↗").text_role(.small)
            .text_color(if (dock_hit.hovered) .strong else .muted).whitespace_nowrap());
        try dtree.lower(ctx, btn);
        if (dock_hit.fired()) action = .open_dock;
    }

    return action;
}

/// Draws one collapsible file header row inside `.cm-bulk-diffs` (`HTML 15007-15032`).
pub fn draw_bulk_file_header(
    ctx: *Context,
    comptime src: std.lang.SourceLocation,
    index: usize,
    path: []const u8,
    lang: []const u8,
    add: u32,
    del: u32,
    hunks: u32,
    is_open: bool,
) Error!BulkFileAction {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const pixels = ctx.metrics.unit == .pixel;

    const row_id = try ctx.make_id(src, .{ .number = index });
    const row_hit = try element.interact(ctx, src, row_id, .{ .tab = null });

    const open = elements.open(ctx);
    var hdr = div().at(@src()).key(index).tag("cm_bulk_file_hdr").flex_row().w(.grow)
        .h(.{ .fixed = bulk_file_header_height(ctx) }).items_center().gap(.sm);
    if (pixels) {
        hdr = hdr.px(.sm)
            .bg(.bubble).fill_override(if (row_hit.hovered) tokens.hover else tokens.surface_2)
            .border(.thin).border_color(.border).border_override(tokens.border_soft)
            .border_sides(.{ .top = true, .left = false, .right = false, .bottom = is_open })
            .overlay_border();
    }
    const hdr_tree = try open.begin_and_close(ctx, hdr);
    defer hdr_tree.end(ctx);

    var action: BulkFileAction = .none;

    // Clickable toggle area: chevron + lang badge + file path
    {
        const left_open = elements.open(ctx);
        const left_tree = try left_open.begin_and_close(
            ctx,
            div().with_id(row_id).hit(row_hit).semantic(.button).accessible_label(path)
                .flex_row().w(.grow).items_center().gap(.xs).overflow_x_hidden(),
        );
        defer left_tree.end(ctx);

        var ctree = elements.open(ctx);
        defer ctree.close();
        const chev = elements.text(if (is_open) "▾" else "▸").at(@src())
            .text_role(.mono).text_color(.muted).whitespace_nowrap();
        try ctree.lower(ctx, chev);
        if (lang.len > 0) try draw_lang_badge(ctx, lang);
        var ptree = elements.open(ctx);
        defer ptree.close();
        try ptree.lower(ctx, elements.text(path).at(@src()).text_role(.mono)
            .text_color(if (row_hit.hovered) .strong else .text).whitespace_nowrap());
        if (row_hit.fired()) action = .toggle;
    }

    var add_buf: [16]u8 = undefined;
    const add_txt = std.mem.print(&add_buf, "+{d}", .{add}) catch "+0";
    var del_buf: [16]u8 = undefined;
    const del_txt = std.mem.print(&del_buf, "-{d}", .{del}) catch "-0";
    var hunk_buf: [24]u8 = undefined;
    const hunk_txt = std.mem.print(&hunk_buf, "{d} {s}", .{
        @max(1, hunks),
        if (hunks <= 1) "hunk" else "hunks",
    }) catch "1 hunk";

    var rtree = elements.open(ctx);
    defer rtree.close();
    try rtree.lower(ctx, elements.text(add_txt).at(@src()).text_role(.mono)
        .text_color(.success).whitespace_nowrap());
    try rtree.lower(ctx, elements.text(del_txt).at(@src()).text_role(.mono)
        .text_color(.danger).whitespace_nowrap());
    try rtree.lower(ctx, elements.text(hunk_txt).at(@src()).text_role(.mono)
        .text_color(.faint_text).whitespace_nowrap());

    const open_id = try ctx.make_id(@src(), .{ .number = index });
    const open_hit = try element.interact(ctx, @src(), open_id, .{ .tab = null });
    var btn = div().with_id(open_id).hit(open_hit).tag("cm_bulk_open_file")
        .semantic(.button).accessible_label("Open file in dock").px(.xs);
    if (pixels) {
        btn = btn.rounded(.inner).bg(.surface)
            .fill_override(if (open_hit.hovered) tokens.hover else tokens.surface)
            .border(.thin).border_color(.border).border_override(tokens.border_soft)
            .overlay_border();
    }
    btn = btn.child(elements.text("↗").text_role(.small)
        .text_color(if (open_hit.hovered) .strong else .muted).whitespace_nowrap());
    try rtree.lower(ctx, btn);
    if (open_hit.fired()) action = .open_file;

    return action;
}

/// Reusable 3px left selection bar (`diff_sel_bar`) for inline diff selected rows.
pub fn selection_bar(rgba: command.Rgba) elements.Element {
    return div().at(@src()).w(.{ .fixed = 3 }).h(.grow).bg(.accent).fill_override(rgba);
}

pub const FloatingCardOptions = struct {
    tag: []const u8,
    x: f32,
    y: f32,
    width: ?f32 = null,
    row: bool = true,
    modal: bool = false,
};

/// Opens a floating anchored Workbench v2 overlay card (selection pill or comment modal)
/// without altering virtualized timeline heights.
pub fn begin_floating_card(
    ctx: *Context,
    src: std.lang.SourceLocation,
    options: FloatingCardOptions,
) Error!void {
    _ = try layer.Overlay.new()
        .layer(if (options.modal) .modal else .menu)
        .origin(.{ .x = options.x, .y = options.y })
        .occlusion(if (options.modal) .block else .except_scroll)
        .shadow(true)
        .card(.{
            .tag = options.tag,
            .direction = if (options.row) .row else .column,
            .width = if (options.width) |w| .{ .fixed = w } else .fit,
            .padding = if (options.row) .menu_hover_inset else .none,
            .gap = if (options.row) .xs else .none,
            .fill = .raised,
            .border = .thin,
            .border_color = .border_focus,
            .radius = .card,
            .align_y = if (options.row) .center else .start,
        })
        .begin(ctx, src);
}

pub fn end_floating_card(ctx: *Context) void {
    layer.Overlay.end(ctx);
}
