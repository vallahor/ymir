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

/// Opens the Workbench v2 `.cm-hdr` bar (`surface_2` fill, `border` / `danger` frame,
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
    const border_rgba = if (failure) tokens.danger else tokens.border;
    var box = div().at(src).tag("script_head").flex_row().w(.grow).h(.grow)
        .px(.md).gap(.sm).items_center()
        .rounded(if (has_body) .none else .group)
        .bg(.bubble).fill_override(tokens.surface_2)
        .border(.thin).border_color(border_tok).border_override(border_rgba)
        .border_sides(.{ .top = true, .left = true, .right = true, .bottom = !has_body })
        .overlay_border();
    if (has_body) {
        // Subtle bottom divider inside the unified card.
        box = box.border_sides(.{ .top = true, .left = true, .right = true, .bottom = true });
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
    const border_rgba = if (failure) tokens.danger else tokens.border;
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
    const border_rgba = if (failure) tokens.danger else tokens.border;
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
    const border_rgba = if (failure) tokens.danger else tokens.border;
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
        .bg(.code).rounded(.card)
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
        .plain => .text,
        .ok => .success,
        .err => .danger,
        .warn => .tool,
        .number => .accent,
        .link => .accent_text,
    };
    var tree = elements.open(ctx);
    defer tree.close();
    const pill = div().at(@src()).key(idx).flex_row().items_center().px(.sm).py(.xs).gap(.xs)
        .rounded(.round).bg(.surface).fill_override(tokens.surface_2)
        .border(.thin).border_color(.border).border_override(tokens.border_soft)
        .overlay_border()
        .child(elements.text(key_text).text_role(.mono).text_color(.faint_text)
            .whitespace_nowrap())
        .child(elements.text(val_text).text_role(.mono).text_color(val_color)
        .whitespace_nowrap());
    try tree.lower(ctx, pill);
}

/// Draws a semantic outcome pill (`[✓ ok]` green or `[✕ err]` red) inside the trace card.
pub fn draw_trace_badge(ctx: *Context, ok: bool, label: []const u8) Error!void {
    const tokens = themes.tokens_of(&ctx.options.theme);
    const fg: ColorToken = if (ok) .success else .danger;
    const fill = if (ok) tokens.success_soft else tokens.danger_soft;
    const border_rgba = if (ok) tokens.success else tokens.danger;
    var tree = elements.open(ctx);
    defer tree.close();
    const pill = div().at(@src()).flex_row().items_center().px(.xs).rounded(.inner)
        .bg(.hover).fill_override(fill)
        .border(.thin).border_color(fg).border_override(border_rgba)
        .overlay_border()
        .child(elements.text(label).text_role(.mono).text_color(fg)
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
    const pill = div().at(@src()).flex_row().items_center().px(.xs).rounded(.inner)
        .bg(.code)
        .border(.thin).border_color(.border).border_override(tokens.border_soft)
        .overlay_border()
        .child(elements.text(lang).text_role(.mono).text_color(.muted)
        .whitespace_nowrap());
    try tree.lower(ctx, pill);
}
