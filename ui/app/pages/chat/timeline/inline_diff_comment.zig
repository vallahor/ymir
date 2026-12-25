//! Workbench v2 Inline Diff Line Selection + Anchored `.sel-action-pill` + Inline Code Comment
//! Modal (`F-08`, HTML 1070-1153, 14672-14897).
//! Zero-drift invariant: the selection highlight paints on existing diff rows (`diff_sel_bg` +
//! `diff_sel_bar`), while the action pill and comment popover render via floating overlay boxes so
//! virtualized timeline row heights never shift.

const std = @import("std");
const titan = @import("titan");

const Context = titan.Context;
const Error = titan.context.Error;
const Id = titan.Id;
const Rect = titan.metrics.Rect;
const elements = titan.elements;
const div = elements.div;

pub const PATH_BYTES_MAX: usize = 512;
pub const COMMENT_BYTES_MAX: usize = 2048;
pub const CODE_BYTES_MAX: usize = 4096;

pub const ActionKind = enum(u8) {
    add_comment,
    prompt_now,
    quote_to_composer,
    copy_lines,
};

/// Structured comment / quote event emitted to `app.zig`
/// (Wave 3 hook: `view.take_inline_diff_comment`).
pub const CommentEvent = struct {
    action: ActionKind = .add_comment,
    path_bytes: [PATH_BYTES_MAX]u8 = undefined,
    path_len: u16 = 0,
    start_line: u32 = 0,
    end_line: u32 = 0,
    comment_bytes: [COMMENT_BYTES_MAX]u8 = undefined,
    comment_len: u16 = 0,
    code_bytes: [CODE_BYTES_MAX]u8 = undefined,
    code_len: u16 = 0,

    pub fn path(ev: *const CommentEvent) []const u8 {
        return ev.path_bytes[0..ev.path_len];
    }

    pub fn comment(ev: *const CommentEvent) []const u8 {
        return ev.comment_bytes[0..ev.comment_len];
    }

    pub fn code(ev: *const CommentEvent) []const u8 {
        return ev.code_bytes[0..ev.code_len];
    }
};

pub const State = struct {
    active: bool = false,
    diff_key: u32 = 0,
    path_bytes: [PATH_BYTES_MAX]u8 = undefined,
    path_len: u16 = 0,
    anchor_idx: u32 = 0,
    focus_idx: u32 = 0,
    anchor_num: u32 = 0,
    focus_num: u32 = 0,
    dragging: bool = false,
    comment_open: bool = false,
    comment_now: bool = false,
    comment_focus: bool = false,
    comment_bytes: [COMMENT_BYTES_MAX]u8 = undefined,
    comment_len: u32 = 0,
    code_bytes: [CODE_BYTES_MAX]u8 = undefined,
    code_len: u16 = 0,
    anchor_box: ?Rect = null,
    pending: ?CommentEvent = null,

    pub fn reset(st: *State) void {
        st.active = false;
        st.dragging = false;
        st.comment_open = false;
        st.comment_now = false;
        st.comment_focus = false;
        st.comment_len = 0;
        st.code_len = 0;
        st.anchor_box = null;
    }

    pub fn path(st: *const State) []const u8 {
        return st.path_bytes[0..st.path_len];
    }

    pub fn range_idx(st: *const State) struct { lo: u32, hi: u32 } {
        return .{
            .lo = @min(st.anchor_idx, st.focus_idx),
            .hi = @max(st.anchor_idx, st.focus_idx),
        };
    }

    pub fn range_num(st: *const State) struct { lo: u32, hi: u32 } {
        return .{
            .lo = @min(st.anchor_num, st.focus_num),
            .hi = @max(st.anchor_num, st.focus_num),
        };
    }

    pub fn contains(st: *const State, diff_key: u32, line_idx: u32) bool {
        if (!st.active or st.diff_key != diff_key) return false;
        const r = st.range_idx();
        return line_idx >= r.lo and line_idx <= r.hi;
    }

    pub fn begin_drag(
        st: *State,
        diff_key: u32,
        file_path: []const u8,
        line_idx: u32,
        line_num: u32,
    ) void {
        st.active = true;
        st.diff_key = diff_key;
        const n = @min(file_path.len, PATH_BYTES_MAX);
        @memcpy(st.path_bytes[0..n], file_path[0..n]);
        st.path_len = @intCast(n);
        st.anchor_idx = line_idx;
        st.focus_idx = line_idx;
        st.anchor_num = line_num;
        st.focus_num = line_num;
        st.dragging = true;
        st.comment_open = false;
        st.comment_len = 0;
        st.code_len = 0;
    }

    pub fn extend_drag(st: *State, diff_key: u32, line_idx: u32, line_num: u32) void {
        if (!st.active or !st.dragging or st.diff_key != diff_key) return;
        st.focus_idx = line_idx;
        st.focus_num = line_num;
    }

    pub fn end_drag(st: *State) void {
        st.dragging = false;
    }

    pub fn begin_frame_capture(st: *State) void {
        st.code_len = 0;
        st.anchor_box = null;
    }

    pub fn capture_line(st: *State, text: []const u8, box: ?Rect) void {
        if (box) |b| st.anchor_box = b;
        if (st.code_len >= CODE_BYTES_MAX) return;
        const rem = CODE_BYTES_MAX - st.code_len;
        if (st.code_len > 0 and rem > 1) {
            st.code_bytes[st.code_len] = '\n';
            st.code_len += 1;
        }
        const avail = CODE_BYTES_MAX - st.code_len;
        const copy_n = @min(text.len, avail);
        @memcpy(st.code_bytes[st.code_len..][0..copy_n], text[0..copy_n]);
        st.code_len += @intCast(copy_n);
    }

    /// Handles `Escape` (closes comment modal before clearing selection) and mouse-up drag finish.
    pub fn handle_events(st: *State, ctx: *Context) void {
        if (!st.active) return;
        for (ctx.frame_events()) |*ev| {
            if (ev.handled) continue;
            switch (ev.data) {
                .mouse => |m| {
                    if (st.dragging and m.action == .release) {
                        st.dragging = false;
                        ctx.refresh(@src());
                    }
                },
                .key => |k| {
                    if (k.action != .press) continue;
                    if (k.code == .escape and k.mods.is_none()) {
                        ctx.handle(ev, @src());
                        if (st.comment_open) {
                            st.comment_open = false;
                        } else {
                            st.reset();
                        }
                        ctx.refresh(@src());
                    } else if (st.comment_open and k.code == .enter and k.mods.is_command()) {
                        ctx.handle(ev, @src());
                        st.emit_event(if (st.comment_now) .prompt_now else .add_comment);
                        st.reset();
                        ctx.refresh(@src());
                    }
                },
                else => {},
            }
        }
    }

    pub fn emit_event(st: *State, kind: ActionKind) void {
        const nums = st.range_num();
        var ev: CommentEvent = .{
            .action = kind,
            .path_len = st.path_len,
            .start_line = nums.lo,
            .end_line = nums.hi,
            .comment_len = @intCast(@min(st.comment_len, COMMENT_BYTES_MAX)),
            .code_len = st.code_len,
        };
        @memcpy(ev.path_bytes[0..ev.path_len], st.path_bytes[0..ev.path_len]);
        @memcpy(ev.comment_bytes[0..ev.comment_len], st.comment_bytes[0..ev.comment_len]);
        @memcpy(ev.code_bytes[0..ev.code_len], st.code_bytes[0..ev.code_len]);
        st.pending = ev;
    }

    pub fn take_event(st: *State) ?CommentEvent {
        const ev = st.pending;
        st.pending = null;
        return ev;
    }

    /// Draws the anchored floating `.sel-action-pill` or inline code comment popover (`F-08`).
    /// Placed in the floating overlay layer so timeline virtualization height stays exact.
    pub fn draw_overlay(st: *State, ctx: *Context) Error!void {
        if (!st.active or st.dragging) return;
        const anchor = st.anchor_box orelse return;
        if (ctx.metrics.unit != .pixel) return;
        const tokens = titan.themes.tokens_of(&ctx.options.theme);
        const vp = ctx.metrics.size;

        if (!st.comment_open) {
            const pill_w: f32 = 340;
            const pill_h: f32 = 32;
            const x = std.math.clamp(anchor.x + 8, 8, @max(8, vp.width - pill_w - 8));
            const below = anchor.y + anchor.height + 4;
            const y = if (below + pill_h <= vp.height - 8)
                below
            else
                @max(8, anchor.y - pill_h - 4);

            try titan.components.ScriptCard.begin_floating_card(ctx, @src(), .{
                .tag = "inline_diff_sel_pill",
                .x = x,
                .y = y,
                .row = true,
                .modal = false,
            });
            defer titan.components.ScriptCard.end_floating_card(ctx);

            if (try draw_pill_btn(
                ctx,
                @src(),
                "inline_sel_comment",
                "Add comment",
                .strong,
                tokens,
            )) {
                st.comment_open = true;
                st.comment_now = false;
                st.comment_focus = true;
                ctx.refresh(@src());
            }
            if (try draw_pill_btn(
                ctx,
                @src(),
                "inline_sel_quote",
                "Quote to composer",
                .strong,
                tokens,
            )) {
                st.emit_event(.quote_to_composer);
                st.reset();
                ctx.refresh(@src());
            }
            if (try draw_pill_btn(ctx, @src(), "inline_sel_copy", "Copy lines", .strong, tokens)) {
                if (st.code_len > 0) try ctx.copy(st.code_bytes[0..st.code_len]);
                st.emit_event(.copy_lines);
                st.reset();
                ctx.refresh(@src());
            }
            if (try draw_pill_btn(ctx, @src(), "inline_sel_close", "×", .muted, tokens)) {
                st.reset();
                ctx.refresh(@src());
            }
            return;
        }

        // Inline Code Comment Modal (`.code-comment-modal`, HTML 14800-14860)
        const modal_w: f32 = std.math.clamp(anchor.width - 16, 300, 560);
        const modal_h: f32 = 148;
        const x = std.math.clamp(anchor.x + 8, 8, @max(8, vp.width - modal_w - 8));
        const below = anchor.y + anchor.height + 4;
        const y = if (below + modal_h <= vp.height - 8)
            below
        else
            @max(8, anchor.y - modal_h - 4);

        const nums = st.range_num();
        var ref_buf: [PATH_BYTES_MAX + 32]u8 = undefined;
        const ref_text = if (nums.lo == nums.hi)
            std.mem.print(&ref_buf, "{s}:{d}", .{ st.path(), nums.lo }) catch st.path()
        else
            std.mem.print(&ref_buf, "{s}:{d}-{d}", .{
                st.path(),
                nums.lo,
                nums.hi,
            }) catch st.path();
        const line_cnt = nums.hi - nums.lo + 1;
        var cnt_buf: [24]u8 = undefined;
        const cnt_text = std.mem.print(&cnt_buf, "{d} {s}", .{
            line_cnt,
            if (line_cnt == 1) "line" else "lines",
        }) catch "1 line";

        try titan.components.ScriptCard.begin_floating_card(ctx, @src(), .{
            .tag = "inline_diff_comment_modal",
            .x = x,
            .y = y,
            .width = modal_w,
            .row = false,
            .modal = true,
        });
        defer titan.components.ScriptCard.end_floating_card(ctx);

        // Modal header
        {
            const hopen = elements.open(ctx);
            const hscope = try hopen.begin_and_close(
                ctx,
                div().at(@src()).flex_row().w(.grow).px(.md).py(.sm).gap(.sm).items_center()
                    .bg(.bubble).fill_override(tokens.surface_2)
                    .border(.thin).border_color(.border).border_override(tokens.border_soft)
                    .border_sides(.{ .top = false, .left = false, .right = false, .bottom = true })
                    .overlay_border(),
            );
            defer hscope.end(ctx);

            var htree = elements.open(ctx);
            defer htree.close();
            try htree.lower(ctx, div().at(@src()).flex_row().w(.grow).gap(.sm).items_center()
                .overflow_x_hidden()
                .child(elements.text(ref_text).text_role(.mono).text_color(.accent_text)
                    .whitespace_nowrap())
                .child(elements.text(cnt_text).text_role(.mono).text_color(.faint_text)
                .whitespace_nowrap()));

            if (try draw_pill_btn(ctx, @src(), "inline_comment_close", "×", .muted, tokens)) {
                st.comment_open = false;
                ctx.refresh(@src());
            }
        }

        // Body: TextField + Footer buttons
        {
            const bopen = elements.open(ctx);
            const bscope = try bopen.begin_and_close(
                ctx,
                div().at(@src()).flex_col().w(.grow).p(.md).gap(.sm),
            );
            defer bscope.end(ctx);

            var buf: titan.TextField.TextBuffer = .{
                .bytes = &st.comment_bytes,
                .len = st.comment_len,
            };
            var field = titan.TextField.new(.{ .number = st.diff_key }).value(&buf);
            field.look.tag = "inline_comment_input";
            field.look.placeholder = "Add a comment…";
            field.look.focus = if (st.comment_focus) true else null;
            st.comment_focus = false;
            _ = try field.show(ctx, @src());
            st.comment_len = buf.len;

            const fopen = elements.open(ctx);
            const fscope = try fopen.begin_and_close(
                ctx,
                div().at(@src()).flex_row().w(.grow).items_center().gap(.sm),
            );
            defer fscope.end(ctx);

            var ftree = elements.open(ctx);
            defer ftree.close();
            try ftree.lower(ctx, div().at(@src()).w(.grow)
                .child(elements.text("⌘Enter").text_role(.mono).text_color(.faint_text)
                .whitespace_nowrap()));

            if (try titan.Button.wide(ctx, @src(), "Cancel", .{ .tag = "inline_comment_cancel" })) {
                st.comment_open = false;
                ctx.refresh(@src());
            }
            if (try titan.Button.wide(ctx, @src(), "Add to prompt", .{
                .tag = "inline_comment_add",
                .variant = .primary,
            })) {
                st.emit_event(.add_comment);
                st.reset();
                ctx.refresh(@src());
            }
            if (try titan.Button.wide(ctx, @src(), "Prompt", .{
                .tag = "inline_comment_prompt",
            })) {
                st.emit_event(.prompt_now);
                st.reset();
                ctx.refresh(@src());
            }
        }
    }
};

fn draw_pill_btn(
    ctx: *Context,
    src: std.lang.SourceLocation,
    tag: []const u8,
    label: []const u8,
    fg: titan.command.ColorToken,
    tokens: titan.themes.SemanticTokens,
) Error!bool {
    const id = try ctx.make_id(src, .none);
    const hit = try titan.element.interact(ctx, src, id, .{ .tab = null });
    var tree = elements.open(ctx);
    defer tree.close();
    var btn = div().with_id(id).hit(hit).tag(tag).semantic(.button)
        .accessible_label(label).px(.sm).py(.xs).rounded(.inner);
    if (hit.hovered) btn = btn.bg(.hover).fill_override(tokens.hover);
    btn = btn.child(elements.text(label).text_role(.small)
        .text_color(if (hit.hovered) .strong else fg).whitespace_nowrap());
    try tree.lower(ctx, btn);
    return hit.fired();
}
