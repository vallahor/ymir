//! Timeline layout helpers matching the reference timeline composition rules:
//! empty/first-run placeholders, item layout keys, adjacent user-message grouping, stepped
//! user-message folding, mail sender tags, overflow tooltips, notice raw-error details,
//! wrapped text/fade cards, right-aligned user image strips/chips, tool status dots, and
//! unseen-divider item layout.

const std = @import("std");
const ymui = @import("ymui");

const Allocator = std.mem.Allocator;
const elements = ymui.elements;
const div = elements.div;
const kit = ymui.components;
const Context = ymui.Context;
const ColorToken = ymui.command.ColorToken;
const TextRole = ymui.metrics.TextRole;
const Radius = ymui.metrics.Radius;

pub const Error = ymui.context.Error;

/// A user message longer than this many UTF-8 codepoints folds to `USER_FOLD_H`.
pub const USER_COLLAPSE_CODEPOINTS: usize = 600;
/// A user message with more than this many lines folds to `USER_FOLD_H`.
pub const USER_COLLAPSE_LINES: usize = 8;
/// Logical px height of a folded user message card.
pub const USER_FOLD_H: f32 = 176;
/// Logical px height of the bottom fade band on a folded card.
pub const USER_FOLD_FADE: f32 = 28;
/// Logical px added per "Show more" step (and removed per "Show less" step).
pub const USER_MORE_H: f32 = 352;
/// Bit width of the per-message step counter (max 63 steps).
pub const USER_MORE_BITS: u6 = 6;
pub const USER_MORE_MAX: u8 = (@as(u8, 1) << USER_MORE_BITS) - 1;

/// Closed set of timeline entry kinds for layout/grouping decisions.
pub const EntryKind = enum(u8) {
    user,
    assistant,
    tool,
    notice,
    system,
    compaction,
    branch,
    custom,
    changes,
};

/// Closed set of tool execution statuses for the row status dot.
pub const ToolStatus = enum(u8) {
    pending,
    running,
    done,
    failed,
    aborted,
};

/// Empty-timeline state inputs for choosing the placeholder label.
pub const EmptyState = struct {
    worker: bool = false,
    worker_text: []const u8 = "",
    starting: bool = false,
    switching: bool = false,
    providers_none: bool = false,
};

/// Exact empty-timeline placeholder text (starting, switching, worker, or default).
pub fn empty_label(state: EmptyState) []const u8 {
    if (state.worker) return state.worker_text;
    if (state.starting) return "Starting the agent…";
    if (state.switching) return "Opening the session…";
    return "Send a prompt to start";
}

/// First-run prompt shown under the empty timeline when no model provider is configured.
/// Returns true when the user clicks "Set up a provider" (to open Settings -> Providers).
pub fn draw_first_run(ctx: *Context) Error!bool {
    var tree = elements.open(ctx);
    defer tree.close();
    var column = try tree.begin(ctx, div().at(@src()).tag("first_run").flex_col().w(.grow)
        .items_center().gap(.md));
    defer column.end(ctx);
    _ = try ymui.label(
        ctx,
        @src(),
        "No model provider is set up yet: add an API key or sign in first",
        .{ .color = .text, .wrap = .none },
    );
    return try ymui.Button.wide(ctx, @src(), "Set up a provider", .{
        .tag = "first_setup",
        .variant = .secondary,
    });
}

/// Deterministic 64-bit mixer for timeline height cache keys.
pub fn mix_key(a: u64, b: u64) u64 {
    var x = a ^ (b +% 0x9e37_79b9_7f4a_7c15 +% (a << 6) +% (a >> 2));
    x ^= x >> 30;
    x *%= 0xbf58_476d_1ce4_e5b9;
    x ^= x >> 27;
    x *%= 0x94d0_49bb_1331_11eb;
    x ^= x >> 31;
    return x;
}

/// Nested child call summary for hashing a tool row's height key.
pub const NestedKey = struct {
    status: ToolStatus = .pending,
    has_progress: bool = false,
};

/// All per-item inputs that affect an item's measured height (equal key -> equal height).
pub const ItemKeyInput = struct {
    kind: EntryKind,
    text_len: usize = 0,
    thinking_len: usize = 0,
    images: u16 = 0,
    title: []const u8 = "",
    starts_run: bool = false,
    ends_run: bool = false,
    open: bool = false,
    worker_refs_gen: u64 = 0,
    fold_hidden: bool = false,
    fold_head: bool = false,
    fold_folded: bool = false,
    fold_dur_ms: u64 = 0,
    group_is_first: bool = false,
    group_member: bool = false,
    group_open: bool = false,
    is_new_at: bool = false,
    md_miss: bool = false,
    md_gen: u64 = 0,
    changes_turn: u64 = 0,
    diff_card_gen: u64 = 0,
    lua_display_gen: u64 = 0,
    has_lua_display: bool = false,
    executed_len: usize = 0,
    executed_shown: usize = 0,
    nested: []const NestedKey = &.{},
    has_tool_progress: bool = false,
    tool_status: ToolStatus = .pending,
    tool_output_len: usize = 0,
    tool_full: bool = false,
    tool_wrap: bool = false,
    img_wait: bool = false,
    img_dims_gen: u64 = 0,
    own_prev: bool = false,
    own_next: bool = false,
    steer: bool = false,
    user_find_hit: bool = false,
    user_more: u8 = 0,
};

/// Computes the height-cache key for a timeline item from content, fold, group, and media state.
pub fn item_key(in: ItemKeyInput) u64 {
    var k = mix_key(@as(u64, @backingInt(in.kind)) + 1, @as(u64, in.text_len));
    if (in.kind == .user or in.kind == .assistant) {
        k = mix_key(k, in.worker_refs_gen);
    }
    k = mix_key(k, @as(u64, in.thinking_len) | (@as(u64, in.images) << 40));
    k = mix_key(
        k,
        @as(u64, @intFromBool(in.starts_run)) |
            (@as(u64, @intFromBool(in.ends_run)) << 1) |
            (@as(u64, @intFromBool(in.open)) << 2),
    );
    k = mix_key(
        k,
        @as(u64, @intFromBool(in.fold_hidden)) |
            (@as(u64, @intFromBool(in.fold_head)) << 1) |
            (@as(u64, @intFromBool(in.fold_folded)) << 2) |
            ((in.fold_dur_ms / 1000) << 3),
    );
    k = mix_key(
        k,
        @as(u64, @intFromBool(in.group_is_first)) |
            (@as(u64, @intFromBool(in.group_member)) << 1) |
            (@as(u64, @intFromBool(in.group_open)) << 2) |
            (@as(u64, @intFromBool(in.is_new_at)) << 3),
    );
    const md_kind = in.kind == .assistant or
        ((in.kind == .compaction or in.kind == .branch or in.kind == .custom) and in.open);
    if (md_kind) {
        k = mix_key(k, if (in.md_miss) in.md_gen else 0);
    }
    if (in.kind == .changes) {
        k = mix_key(mix_key(k, in.changes_turn), in.diff_card_gen);
    }
    if (in.kind == .tool) {
        k = mix_key(k, in.lua_display_gen);
        k = mix_key(k, @as(u64, @intFromBool(in.has_lua_display)));
        k = mix_key(k, @as(u64, in.executed_len) | (@as(u64, in.executed_shown) << 40));
        k = mix_key(k, @as(u64, in.nested.len));
        for (in.nested) |child| {
            k = mix_key(
                k,
                @as(u64, @backingInt(child.status)) |
                    (@as(u64, @intFromBool(child.has_progress)) << 8),
            );
        }
        k = mix_key(k, @as(u64, @intFromBool(in.has_tool_progress)));
        k = mix_key(
            k,
            @as(u64, @backingInt(in.tool_status)) | (@as(u64, in.tool_output_len) << 8),
        );
        k = mix_key(k, @as(u64, @intFromBool(in.tool_full)));
        k = mix_key(k, @as(u64, @intFromBool(in.tool_wrap)));
    }
    k = mix_key(k, std.hash.Wyhash.hash(0, in.title));
    if (in.img_wait) k = mix_key(k, in.img_dims_gen);
    if (in.kind == .user) {
        k = mix_key(
            k,
            @as(u64, @intFromBool(in.own_prev)) |
                (@as(u64, @intFromBool(in.own_next)) << 1) |
                (@as(u64, @intFromBool(in.steer)) << 2) |
                (@as(u64, @intFromBool(in.open or in.user_find_hit)) << 3) |
                (@as(u64, in.user_more) << 4),
        );
    }
    return k;
}

/// Whether a non-tool item draws anything visible (trimmed text or thinking content).
pub fn draws_message(kind: EntryKind, text: []const u8, thinking: []const u8) bool {
    if (kind == .tool) return false;
    return std.mem.trim(u8, text, " \t\r\n").len > 0 or thinking.len > 0;
}

/// Whether an item closes a contiguous tool run (notices and empty messages do not).
pub fn closes_run(kind: EntryKind, text: []const u8) bool {
    if (kind == .tool or kind == .notice) return false;
    return std.mem.trim(u8, text, " \t\r\n").len > 0;
}

/// Whether an item participates in a tool run (tools, or unfolded thinking-only assistant rows).
pub fn in_run(kind: EntryKind, text: []const u8, thinking: []const u8, folded: bool) bool {
    if (kind == .tool) return true;
    return kind == .assistant and thinking.len > 0 and !folded and !closes_run(kind, text);
}

/// Row view used by `own_neighbor` to scan past hidden and empty messages.
pub const NeighborItem = struct {
    kind: EntryKind,
    hidden: bool = false,
    text: []const u8 = "",
    thinking: []const u8 = "",
};

/// Bidirectional neighbor scan (`dir = -1` or `+1`): returns true when the nearest visible
/// neighbor of `index` (skipping hidden items and empty user/assistant items) is a user message.
pub fn own_neighbor(items: []const NeighborItem, index: usize, dir: i8) bool {
    std.debug.assert(dir == -1 or dir == 1);
    var pos: isize = @as(isize, @intCast(index)) + dir;
    const len: isize = @intCast(items.len);
    while (pos >= 0 and pos < len) : (pos += dir) {
        const it = items[@intCast(pos)];
        const empty = (it.kind == .user or it.kind == .assistant) and
            !draws_message(it.kind, it.text, it.thinking);
        if (it.hidden or empty) continue;
        return it.kind == .user;
    }
    return false;
}

/// Counts UTF-8 codepoints in `text` (falling back to 1 per invalid byte).
fn utf8_codepoint_count(text: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i += @min(seq_len, text.len - i);
        count += 1;
    }
    return count;
}

/// Returns true when a sent user message exceeds the fold threshold (>600 codepoints or >8 lines).
pub fn user_collapses(shown: []const u8) bool {
    const trimmed = std.mem.trim(u8, shown, " \t\r\n");
    if (trimmed.len == 0) return false;
    if (utf8_codepoint_count(trimmed) > USER_COLLAPSE_CODEPOINTS) return true;
    const lines = std.mem.count(u8, trimmed, "\n") + 1;
    return lines > USER_COLLAPSE_LINES;
}

/// Stepped fold state for long user messages ("Show more" / "Show less" / "Show full message").
pub const UserFoldState = struct {
    steps: std.AutoHashMapUnmanaged(usize, u8) = .empty,
    opened: std.AutoHashMapUnmanaged(usize, void) = .empty,

    pub fn deinit(self: *UserFoldState, gpa: Allocator) void {
        self.steps.deinit(gpa);
        self.opened.deinit(gpa);
    }

    pub fn clear(self: *UserFoldState) void {
        self.steps.clearRetainingCapacity();
        self.opened.clearRetainingCapacity();
    }

    /// How many "Show more" steps message `index` is open (0 = folded to `USER_FOLD_H`).
    pub fn user_more(self: *const UserFoldState, index: usize) u8 {
        return self.steps.get(index) orelse 0;
    }

    /// Sets the step count for message `index` (masked to 6 bits; 0 removes the entry).
    pub fn user_more_set(
        self: *UserFoldState,
        gpa: Allocator,
        index: usize,
        n: u8,
    ) Allocator.Error!void {
        const masked = n & USER_MORE_MAX;
        if (masked == 0) {
            _ = self.steps.remove(index);
        } else {
            try self.steps.put(gpa, index, masked);
        }
    }

    /// Marks message `index` as fully opened ("Show full message") or collapsed back.
    pub fn set_open(
        self: *UserFoldState,
        gpa: Allocator,
        index: usize,
        open: bool,
    ) Allocator.Error!void {
        if (open) {
            try self.opened.put(gpa, index, {});
        } else {
            _ = self.opened.remove(index);
        }
    }

    /// Whether a foldable user message shows whole (explicitly opened or active find hit).
    pub fn user_open(self: *const UserFoldState, index: usize, find_hit: bool) bool {
        return find_hit or self.opened.contains(index);
    }

    /// Maximum bubble height in logical pixels (0 means unclamped / full height).
    pub fn max_height(self: *const UserFoldState, index: usize, find_hit: bool, scale: f32) f32 {
        if (self.user_open(index, find_hit)) return 0;
        const step_count: f32 = @floatFromInt(self.user_more(index));
        return (USER_FOLD_H + step_count * USER_MORE_H) * scale;
    }
};

/// Worker id-to-tab-label mapping entry for `sender_label`.
pub const WorkerRef = struct {
    id: []const u8,
    label: []const u8,
};

/// Resolves a mail sender id to a display label ("Main", "Oracle", worker label, or raw id).
pub fn sender_label(sender: []const u8, workers: []const WorkerRef) []const u8 {
    if (std.mem.startsWith(u8, sender, "sup:")) return "Main";
    if (std.mem.eql(u8, sender, "oracle")) return "Oracle";
    for (workers) |w| {
        if (std.mem.eql(u8, w.id, sender)) return w.label;
    }
    return sender;
}

/// Draws the accent "From <sender>" tag over a mail/steer message with a sender id tooltip.
pub fn draw_mail_tag(ctx: *Context, sender: []const u8, workers: []const WorkerRef) Error!void {
    const name = sender_label(sender, workers);
    var label_buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&label_buf, "From {s}", .{name}) catch "From";
    var tip_buf: [320]u8 = undefined;
    const tip = std.fmt.bufPrint(
        &tip_buf,
        "Sent by {s} (a worker or another session), not typed by you",
        .{sender},
    ) catch sender;
    const id = id: {
        var tree = elements.open(ctx);
        defer tree.close();
        break :id try tree.lower_id(ctx, div().at(@src()).tag("mail_tag").gap(.xs).items_center()
            .child(kit.Label.small(text).text_color(.accent).whitespace_nowrap()));
    };
    try ymui.Tooltip.new(id).text(tip).side(.above).show(ctx);
}

/// Draws a single-line label; attaches an `.above` tooltip with the full text when it overflows.
pub fn draw_label_tip(
    ctx: *Context,
    text: []const u8,
    max_width: f32,
    opts: ymui.element.LabelOptions,
) Error!bool {
    const id = try ymui.label(ctx, @src(), text, opts);
    const measured = ctx.text_size(opts.role, text).width;
    if (measured > max_width) {
        try ymui.Tooltip.new(id).text(text).side(.above).show(ctx);
        return true;
    }
    return false;
}

/// Draws the "Details" / "Hide details" toggle under an error notice, and the wrapped raw error
/// text in faint monospace when open. Returns true when toggled on this frame.
pub fn draw_system_details(
    ctx: *Context,
    index: usize,
    raw: []const u8,
    open: *bool,
) Error!bool {
    const label = if (open.*) "Hide details" else "Details";
    _ = try ymui.column_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .grow,
        .align_x = .center,
        .gap = .xs,
    });
    defer ymui.column_end(ctx);
    const clicked = try ymui.Button.draw(ctx, @src(), label, .{
        .tag = "err_details",
        .variant = .subtle,
        .size = .compact,
    });
    var toggled = false;
    if (clicked) {
        open.* = !open.*;
        toggled = true;
        ctx.refresh(@src());
    }
    if (open.* and raw.len > 0) {
        _ = try ymui.label(ctx, @src(), raw, .{
            .tag = "err_details_raw",
            .role = .mono,
            .color = .faint,
            .wrap = .words,
        });
    }
    return toggled;
}

/// Estimates wrapped text height for `text` inside `width` using the frame metrics.
pub fn measure_wrapped(ctx: *const Context, text: []const u8, width: f32, role: TextRole) f32 {
    if (text.len == 0) return 0;
    const min_w = @max(ctx.text_size(role, "M").width, 1);
    const avail = @max(width, min_w);
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |para| {
        const pw = ctx.text_size(role, para).width;
        const wrapped_lines: usize = if (pw <= avail)
            1
        else
            @intFromFloat(@ceil(pw / avail));
        lines += @max(wrapped_lines, 1);
    }
    return @as(f32, @floatFromInt(lines)) * ctx.metrics.line;
}

/// Draws wrapped text and returns its measured height.
pub fn draw_wrapped(
    ctx: *Context,
    text: []const u8,
    width: f32,
    role: TextRole,
    color: ColorToken,
) Error!f32 {
    const h = measure_wrapped(ctx, text, width, role);
    _ = try ymui.label(ctx, @src(), text, .{
        .role = role,
        .color = color,
        .wrap = .words,
    });
    return h;
}

/// Styling and fold-clamp options for `draw_card`.
pub const CardOptions = struct {
    max_h: f32 = 0,
    pad_x: f32 = 12,
    pad_y: f32 = 8,
    radius: Radius = .card,
    fill: ColorToken = .surface,
    border: ColorToken = .border,
    role: TextRole = .ui,
    color: ColorToken = .text,
};

pub const CardMetrics = struct {
    height: f32,
    full_height: f32,
    cut: bool,
    fade_height: f32,
};

/// Computes card height, full height, whether it cuts at `max_h`, and the bottom fold fade band.
pub fn measure_card(
    ctx: *const Context,
    text: []const u8,
    width: f32,
    opts: CardOptions,
) CardMetrics {
    const min_w = @max(ctx.text_size(opts.role, "M").width, 1);
    const inner_w = @max(width - 2 * opts.pad_x, min_w);
    const full_h = measure_wrapped(ctx, text, inner_w, opts.role) + 2 * opts.pad_y;
    const cut = opts.max_h > 0 and full_h > opts.max_h;
    const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / 20.0 else 1.0;
    return .{
        .height = if (cut) opts.max_h else full_h,
        .full_height = full_h,
        .cut = cut,
        .fade_height = if (cut) USER_FOLD_FADE * scale else 0,
    };
}

/// Draws wrapped text inside a rounded bordered card, clipping to `max_h` with a fold fade.
pub fn draw_card(
    ctx: *Context,
    text: []const u8,
    width: f32,
    opts: CardOptions,
) Error!CardMetrics {
    const m = measure_card(ctx, text, width, opts);
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "timeline_card",
        .width = .{ .fixed = width },
        .height = if (m.cut) .{ .fixed = m.height } else .fit,
        .padding = .sm,
        .fill = opts.fill,
        .border = .thin,
        .border_color = opts.border,
        .radius = opts.radius,
        .clip_y = m.cut,
    });
    defer ymui.column_end(ctx);
    _ = try ymui.label(ctx, @src(), text, .{
        .role = opts.role,
        .color = opts.color,
        .wrap = .words,
    });
    if (m.cut) {
        _ = try ymui.box_begin(ctx, @src(), .{
            .tag = "card_fold_fade",
            .width = .grow,
            .height = .{ .fixed = m.fade_height },
            .fill = opts.fill,
        });
        ymui.box_end(ctx);
    }
    return m;
}

/// Formats an image attachment chip label ("image" for a single attachment, else "image N").
pub fn image_chip_label(total: usize, one_based: usize, buf: []u8) []const u8 {
    if (total == 1) return "image";
    return std.fmt.bufPrint(buf, "image {d}", .{one_based}) catch "image";
}

/// Right-click result from `draw_image_chips` so callers can open `ctx_menu.open_image`.
pub const ImageChipAction = struct {
    index: usize,
    src: []const u8,
};

/// Draws right-aligned numbered image attachment chips ("image", "image 2", ...), stopping when
/// remaining width runs out. Returns the right-clicked chip so the caller can open its menu.
/// reference: src/gui/app_layout.odin:1138-1152 (`image_chips`: height small line + 8, width
/// 8 + height + label + 10, 6 apart, bubble fill, 8 radius, border_focus while hovered, the
/// image icon at 6 then the label in dim)
pub fn draw_image_chips(
    ctx: *Context,
    srcs: []const []const u8,
    max_width: f32,
) Error!?ImageChipAction {
    if (srcs.len == 0) return null;
    const scale = ctx.metrics.line / 20;
    const height = image_chip_height(ctx);
    var remaining = max_width;
    var shown: usize = 0;
    // Right to left: the last image ends at the edge; the first ones drop when the room ends.
    var k: usize = srcs.len;
    while (k > 0) : (k -= 1) {
        var lbuf: [32]u8 = undefined;
        const label = image_chip_label(srcs.len, k, &lbuf);
        const chip_w = 8 * scale + height + ctx.text_size(.small, label).width + 10 * scale;
        if (chip_w > remaining) break;
        remaining -= chip_w + 6 * scale;
        shown += 1;
    }
    // The row keeps its height with no chip, as the band of the bubble counts it.
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "image_chips",
        .width = .grow,
        .height = .{ .fixed = height },
    });
    defer ymui.row_end(ctx);
    try ymui.spacer(ctx, @src(), .none);

    var action: ?ImageChipAction = null;
    for (srcs.len - shown..srcs.len) |i| {
        var lbuf: [32]u8 = undefined;
        const label = image_chip_label(srcs.len, i + 1, &lbuf);
        if (i > srcs.len - shown) {
            _ = try ymui.box_begin(ctx, @src(), .{
                .key = .{ .number = i },
                .width = .{ .fixed = 6 * scale },
            });
            ymui.box_end(ctx);
        }
        const id = try ctx.make_id(@src(), .{ .number = i });
        const hovered = if (ctx.box_of(id)) |box| ctx.hovered(.{ .id = id, .box = box }) else false;
        try ymui.element.box_open(ctx, id, .{
            .tag = "image_chip",
            .direction = .row,
            .height = .{ .fixed = height },
            .align_y = .center,
            .fill = .bubble,
            .border = .thin,
            .border_color = if (hovered) .border_focus else .border,
            .radius = .card,
        });
        try fixed_gap(ctx, @src(), 6 * scale);
        _ = try ymui.box_begin(ctx, @src(), .{
            .width = .{ .fixed = height },
            .height = .{ .fixed = height },
            .align_x = .center,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), ymui.command.Icon.image.glyph(), .{
            .icon = .image,
            .color = .muted,
            .wrap = .none,
        });
        ymui.box_end(ctx);
        _ = try ymui.label(ctx, @src(), label, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
        // The label's room ends 10 after the label, and it starts 6 after the icon's 6.
        try fixed_gap(ctx, @src(), 12 * scale);
        ymui.element.box_end(ctx);
        if (ctx.box_of(id)) |box| {
            const target: ymui.context.Target = .{ .id = id, .box = box };
            for (ctx.frame_events()) |*ev| {
                if (ev.handled) continue;
                switch (ev.data) {
                    .mouse => |m| {
                        if (m.action == .press and m.button == .right and
                            box.contains(m.position) and ctx.hovered(target))
                        {
                            ctx.handle(ev, @src());
                            action = .{ .index = i, .src = srcs[i] };
                        }
                    },
                    else => {},
                }
            }
        }
    }
    return action;
}

/// The height of an image chip: a small line and 8 (reference: src/gui/app_layout.odin:584).
pub fn image_chip_height(ctx: *const Context) f32 {
    return ctx.text_size(.small, "Ag").height + 8 * (ctx.metrics.line / 20);
}

/// An empty box `width` wide in a row.
fn fixed_gap(ctx: *Context, src: std.lang.SourceLocation, width: f32) Error!void {
    _ = try ymui.box_begin(ctx, src, .{ .width = .{ .fixed = width } });
    ymui.box_end(ctx);
}

/// Filters user message attachments to only the ones currently expanded inline below the bubble.
pub fn filter_shown_images(
    all_srcs: []const []const u8,
    shown_mask: []const bool,
    out: [][]const u8,
) [][]const u8 {
    var count: usize = 0;
    const limit = @min(all_srcs.len, shown_mask.len);
    for (0..limit) |i| {
        if (shown_mask[i] and count < out.len) {
            out[count] = all_srcs[i];
            count += 1;
        }
    }
    return out[0..count];
}

/// Draws the right-aligned row of expanded user-message images below the user bubble.
pub fn draw_user_images(ctx: *Context, shown_srcs: []const []const u8) Error!f32 {
    if (shown_srcs.len == 0) return 0;
    const row_h = ctx.metrics.line * 4;
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "user_images",
        .width = .grow,
        .height = .{ .fixed = row_h },
        .gap = .sm,
    });
    defer ymui.row_end(ctx);
    try ymui.spacer(ctx, @src(), .none);
    for (shown_srcs, 0..) |src, i| {
        _ = try ymui.box_begin(ctx, @src(), .{
            .key = .{ .number = i },
            .tag = "user_image_tile",
            .width = .{ .fixed = row_h },
            .height = .{ .fixed = row_h },
            .fill = .surface,
            .border = .thin,
            .border_color = .border,
            .radius = .card,
        });
        _ = try ymui.label(ctx, @src(), src, .{
            .role = .small,
            .color = .faint,
            .wrap = .none,
        });
        ymui.box_end(ctx);
    }
    return row_h;
}

/// Maps a tool execution status to its reference indicator dot color token.
pub fn tool_dot(status: ToolStatus) ColorToken {
    return switch (status) {
        .running => .accent,
        .failed => .danger,
        .aborted => .muted,
        .pending, .done => .faint,
    };
}

/// Whether the "New since" unseen divider sits immediately above item `index`.
pub fn should_draw_unseen(index: usize, new_at: ?usize) bool {
    return if (new_at) |n| index + 1 == n else false;
}

/// Adds the unseen divider height to `entry_height` when `index + 1 == new_at`.
pub fn layout_item_height(
    entry_height: f32,
    index: usize,
    new_at: ?usize,
    divider_height: f32,
) f32 {
    return if (should_draw_unseen(index, new_at)) entry_height + divider_height else entry_height;
}

/// Action returned by `draw_user_fold_buttons` when the user clicks a fold control.
pub const UserFoldAction = enum(u8) { none, less, more, full };

/// Draws the stepped fold controls under a long user bubble in exact order:
/// `Show less` (when stepped open or whole), `Show more` and `Show full message` (when cut).
/// reference: src/gui/app_layout.odin (user_more stepped fold).
pub fn draw_user_fold_buttons(
    ctx: *Context,
    row_index: u32,
    can_less: bool,
    can_more: bool,
    height: f32,
) Error!UserFoldAction {
    if (!can_less and !can_more) return .none;
    var action: UserFoldAction = .none;
    _ = try ymui.row_begin(ctx, @src(), .{
        .key = .{ .number = row_index },
        .tag = "user_fold_bar",
        .width = .{ .percent = 1 },
        .height = .{ .fixed = height },
        .gap = .sm,
        .align_x = .end,
        .align_y = .center,
    });
    defer ymui.row_end(ctx);
    if (can_less) {
        if (try ymui.Button.draw(ctx, @src(), "Show less", .{
            .key = .{ .number = row_index },
            .tag = "user_show_less",
            .variant = .link,
            .size = .compact,
        })) action = .less;
    }
    if (can_more) {
        if (try ymui.Button.draw(ctx, @src(), "Show more", .{
            .key = .{ .number = row_index },
            .tag = "user_show_more",
            .variant = .link,
            .size = .compact,
        })) action = .more;
        if (try ymui.Button.draw(ctx, @src(), "Show full message", .{
            .key = .{ .number = row_index },
            .tag = "user_show_full",
            .variant = .link,
            .size = .compact,
        })) action = .full;
    }
    return action;
}

/// The width of the fold controls `draw_user_fold_buttons` draws for these flags: each link
/// button's text and side padding, and the gaps between them; 0 with no control.
pub fn user_fold_width(ctx: *const Context, can_less: bool, can_more: bool) f32 {
    const link_style = ctx.options.theme.style_of(ymui.Button.Variant.link.style());
    const border: f32 = @floatFromInt(ctx.metrics.border(link_style.border));
    const pad: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const gap: f32 = @floatFromInt(ctx.metrics.space(.sm));
    const texts = [_][]const u8{ "Show less", "Show more", "Show full message" };
    const shown = [_]bool{ can_less, can_more, can_more };
    var width: f32 = 0;
    var count: u32 = 0;
    for (texts, shown) |text, on| {
        if (!on) continue;
        width += ctx.label_size(.{}, text).width + 2 * (pad + border);
        count += 1;
    }
    if (count == 0) return 0;
    return width + @as(f32, @floatFromInt(count - 1)) * gap;
}

/// Computes the step count to fall back to when clicking "Show less" from a fully opened message:
/// the largest step `k` whose `USER_FOLD_H + k * USER_MORE_H` stays strictly below `full_h`.
pub fn step_below_full(full_h: f32, scale: f32) u8 {
    const base = USER_FOLD_H * scale;
    const step = USER_MORE_H * scale;
    if (full_h <= base or step <= 0) return 0;
    const raw: u32 = @intFromFloat(@floor((full_h - base - 0.001) / step));
    return @intCast(@min(raw, USER_MORE_MAX));
}

/// The most messages that one automatic delivery splits into; the last part keeps the rest.
pub const NOTICE_PARTS_MAX = 32;

/// One message of an automatic delivery: its offset and length in the delivery's text.
pub const NoticePart = struct { start: u32, len: u32 };

/// Splits a delivery of automatic messages at each blank line that starts another message.
/// reference: src/agent/auto_notice.odin:13-30 (auto_notice_parts)
pub fn auto_notice_parts(text: []const u8, out: *[NOTICE_PARTS_MAX]NoticePart) []NoticePart {
    std.debug.assert(text.len <= std.math.maxInt(u32));
    // With a nonce, an untagged "[ymir…" head is quoted text (notice_nonce.odin).
    const nonce = notice_nonce_of(text);
    var count: u32 = 0;
    var start: usize = 0;
    var scan: usize = 0;
    while (scan < text.len) {
        const blank = std.mem.find(u8, text[scan..], "\n\n") orelse break;
        const next = scan + blank + 2;
        const rest = text[next..];
        const own = nonce.len == 0 or !std.mem.startsWith(u8, rest, "[ymir") or
            notice_tagged(rest, nonce);
        if (count + 1 < out.len and own and is_auto_notice(rest)) {
            out[count] = .{ .start = @intCast(start), .len = @intCast(next - 2 - start) };
            count += 1;
            start = next;
        }
        scan = next;
    }
    out[count] = .{ .start = @intCast(start), .len = @intCast(text.len - start) };
    return out[0 .. count + 1];
}

/// Whether `raw` starts with a message that ymir delivers on its own (mail, a steer, a wake,
/// the oracle, a claim, a worker's end).
/// reference: src/agent/auto_notice.odin:34-87 (auto_notice: a kind other than None)
pub fn is_auto_notice(raw: []const u8) bool {
    var text = std.mem.trim(u8, raw, " \t\r\n");
    if (notice_head(text)) |head| {
        if (std.mem.eql(u8, head.name, "[ymir urgent message") and
            std.mem.startsWith(u8, head.rest, " "))
        {
            text = std.mem.trim(u8, head.rest, " \t\r\n");
        }
    }
    if (std.mem.startsWith(u8, text, "Your turn: ") and
        std.mem.find(u8, text, " is yours now. Release it (") != null) return true;
    if (std.mem.startsWith(u8, text, "[ymir_worker ")) {
        const head = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
        const close = std.mem.findScalar(u8, head, ']') orelse return false;
        const name = std.mem.trim(u8, head[close + 1 ..], " \t\r\n");
        if (!std.mem.startsWith(u8, name, "**")) return false;
        return std.mem.find(u8, name[2..], "**") != null;
    }
    if (std.mem.startsWith(u8, text, "[ymir steer from ")) {
        if (std.mem.findScalar(u8, text, ']') != null) return true;
    }
    inline for (.{ "[ymir oracle", "[ymir wake" }) |wrapper| {
        const head = notice_head(text);
        if (head != null and std.mem.eql(u8, head.?.name, wrapper)) {
            const mail = std.mem.find(u8, text, "\n\n#") orelse return true;
            text = text[mail + 2 ..];
        }
    }
    if (!std.mem.startsWith(u8, text, "#")) return false;
    const head = text[0 .. std.mem.findScalar(u8, text, '\n') orelse return false];
    const from = std.mem.find(u8, head, " from ") orelse return false;
    if (from <= 1) return false;
    _ = std.fmt.parseInt(i64, head[1..from], 10) catch return false;
    const sender = head[from + " from ".len ..];
    if (std.mem.startsWith(u8, sender, "sup:")) return sender.len > 1;
    const end = std.mem.findAny(u8, sender, ", (:") orelse return false;
    return end > 0;
}

/// Parsed compact header and body for an automatic mail/steer/wake/oracle notice row.
pub const AutoNotice = struct {
    header: []const u8,
    body: []const u8,
    kind: NoticeKind = .message,
};

/// The kind of an automatic message: it picks the icon of its header.
/// reference: src/agent/auto_notice.odin:6 (Auto_Notice_Kind)
pub const NoticeKind = enum { message, claim, wake, worker_end, worker_failed };

/// Hex characters of the nonce that tags ymir's own notices in a delivery.
/// reference: src/agent/notice_nonce.odin:10
pub const NONCE_LEN = 8;

/// The nonce of a delivery: its last line is "[ymir #<nonce>] …" ("" = none).
/// reference: src/agent/notice_nonce.odin:46-54 (notice_nonce_of)
pub fn notice_nonce_of(text: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, text, " \t\r\n");
    const last = t[if (std.mem.findScalarLast(u8, t, '\n')) |nl| nl + 1 else 0..];
    const prefix = "[ymir #";
    if (last.len <= prefix.len + NONCE_LEN) return "";
    if (!std.mem.startsWith(u8, last, prefix)) return "";
    if (last[prefix.len + NONCE_LEN] != ']') return "";
    const nonce = last[prefix.len..][0..NONCE_LEN];
    return if (nonce_hex(nonce)) nonce else "";
}

/// Whether a notice head (its text up to ']') carries this nonce.
/// reference: src/agent/notice_nonce.odin:57-60 (notice_tagged)
pub fn notice_tagged(head: []const u8, nonce: []const u8) bool {
    const e = std.mem.findScalar(u8, head, ']') orelse return false;
    if (e == 0 or e < nonce.len + 2) return false;
    const tag = head[e - nonce.len - 2 .. e];
    return std.mem.startsWith(u8, tag, " #") and std.mem.eql(u8, tag[2..], nonce);
}

/// A "[ymir…" head up to its first ']' without its nonce tag, and the text after the ']'.
pub const NoticeHead = struct { name: []const u8, rest: []const u8 };

/// The head of a notice: "[ymir_worker completed #1a2b3c4d] **w**" gives the name
/// "[ymir_worker completed" and the rest " **w**"; null when `text` has no "[ymir" head.
/// reference: src/agent/notice_nonce.odin:62-69 (notice_untag)
pub fn notice_head(text: []const u8) ?NoticeHead {
    if (!std.mem.startsWith(u8, text, "[ymir")) return null;
    const e = std.mem.findScalar(u8, text, ']') orelse return null;
    var name = text[0..e];
    if (e > NONCE_LEN + 2) {
        const k = e - NONCE_LEN - 2;
        if (std.mem.eql(u8, text[k..][0..2], " #") and nonce_hex(text[k + 2 .. e])) {
            name = text[0..k];
        }
    }
    return .{ .name = name, .rest = text[e + 1 ..] };
}

fn nonce_hex(text: []const u8) bool {
    for (text) |c| {
        if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    }
    return true;
}

fn notice_sender_label(sender: []const u8, workers: []const WorkerRef) []const u8 {
    if (std.mem.startsWith(u8, sender, "sup:")) return "supervisor";
    if (std.mem.eql(u8, sender, "oracle")) return "oracle";
    for (workers) |w| {
        if (std.mem.eql(u8, w.id, sender)) return w.label;
    }
    return sender;
}

/// Parses an automatic notice body (`x-ymir/notice`) into a compact `<sender> · <kind>` header
/// and remaining message body.
/// reference: ui/gui/testdata/headless/mail_from.txt
pub fn parse_automatic_notice(
    raw: []const u8,
    workers: []const WorkerRef,
    header_buf: *[256]u8,
) AutoNotice {
    var text = std.mem.trim(u8, raw, " \t\r\n");

    // Unwrap `[ymir wake] a message came\n\n...` wrapper when mail follows it.
    if (notice_head(text)) |head| if (std.mem.eql(u8, head.name, "[ymir wake")) {
        const after_tag = std.mem.trimStart(u8, head.rest, " \t");
        if (std.mem.find(u8, after_tag, "\n\n")) |sep| {
            const rest = std.mem.trimStart(u8, after_tag[sep + 2 ..], " \t\r\n");
            if (rest.len > 0) text = rest;
        } else {
            return .{ .header = "ymir · Wake", .body = after_tag, .kind = .wake };
        }
    };

    // Unwrap `[ymir urgent message] ` prefix.
    if (notice_head(text)) |head| if (std.mem.eql(u8, head.name, "[ymir urgent message")) {
        text = std.mem.trimStart(u8, head.rest, " \t\r\n");
    };

    // `[ymir steer from <sender>]\n<body>`
    if (notice_head(text)) |head| if (std.mem.startsWith(u8, head.name, "[ymir steer from ")) {
        const raw_sender = std.mem.trim(u8, head.name["[ymir steer from ".len..], " \t");
        const sender = notice_sender_label(raw_sender, workers);
        const body = std.mem.trimStart(u8, head.rest, " \t\r\n");
        const header = std.fmt.bufPrint(header_buf, "{s} · Message → me", .{sender}) catch
            "supervisor · Message → me";
        return .{ .header = header, .body = body };
    };

    // `[ymir oracle] <body>`
    if (notice_head(text)) |head| if (std.mem.eql(u8, head.name, "[ymir oracle")) {
        const body = std.mem.trimStart(u8, head.rest, " \t\r\n");
        return .{ .header = "oracle · Message → me", .body = body };
    };

    // `[ymir_worker completed|FAILED|cancelled] **<name>** (runId `<id>`, ...)\n<body>`
    // reference: src/agent/auto_notice.odin:39-55
    if (std.mem.startsWith(u8, text, "[ymir_worker ")) {
        const first_nl = std.mem.findScalar(u8, text, '\n') orelse text.len;
        const head = std.mem.trimEnd(u8, text[0..first_nl], " \t\r");
        if (std.mem.findScalar(u8, head, ']')) |close| {
            const name_part = std.mem.trimStart(u8, head[close + 1 ..], " \t");
            if (std.mem.startsWith(u8, name_part, "**")) {
                if (std.mem.find(u8, name_part[2..], "**")) |end_rel| {
                    const raw_name = name_part[2 .. 2 + end_rel];
                    var worker_id: []const u8 = "";
                    if (std.mem.find(u8, head, "runId `")) |rid_pos| {
                        const rest = head[rid_pos + "runId `".len ..];
                        if (std.mem.findScalar(u8, rest, '`')) |tick| {
                            worker_id = rest[0..tick];
                        }
                    }
                    const ref = if (worker_id.len > 0) worker_id else raw_name;
                    const resolved = notice_sender_label(ref, workers);
                    const sender = if (worker_id.len > 0 and std.mem.eql(u8, resolved, worker_id))
                        raw_name
                    else
                        resolved;
                    const tag = head[0..close];
                    const failed = std.mem.find(u8, tag, "FAILED") != null or
                        std.mem.find(u8, tag, "cancelled") != null;
                    const kind = if (failed) "Worker failed" else "Worker ended";
                    const body = if (first_nl < text.len)
                        std.mem.trim(u8, text[first_nl + 1 ..], " \t\r\n")
                    else
                        "";
                    const header = std.fmt.bufPrint(
                        header_buf,
                        "{s} · {s}",
                        .{ sender, kind },
                    ) catch sender;
                    return .{
                        .header = header,
                        .body = body,
                        .kind = if (failed) .worker_failed else .worker_end,
                    };
                }
            }
        }
    }

    // `Your turn: <body>`
    if (std.mem.startsWith(u8, text, "Your turn:")) {
        const body = std.mem.trimStart(u8, text["Your turn:".len..], " \t\r\n");
        return .{ .header = "ymir · Claim granted", .body = body, .kind = .claim };
    }

    // `#<N> from <sender>[, the answer to your #<M>]:\n<body>`
    if (text.len > 1 and text[0] == '#') {
        const first_nl = std.mem.findScalar(u8, text, '\n') orelse text.len;
        const first_line = std.mem.trimEnd(u8, text[0..first_nl], " \t\r");
        if (std.mem.find(u8, first_line, " from ")) |from_pos| {
            const after_from = first_line[from_pos + " from ".len ..];
            const colon = std.mem.findScalarLast(u8, after_from, ':') orelse after_from.len;
            const clause = std.mem.trim(u8, after_from[0..colon], " \t");
            const body = if (first_nl < text.len)
                std.mem.trimStart(u8, text[first_nl + 1 ..], "\r\n")
            else
                "";
            const answer_marker = ", the answer to your #";
            if (std.mem.find(u8, clause, answer_marker)) |ans_pos| {
                const raw_sender = std.mem.trim(u8, clause[0..ans_pos], " \t");
                const reply_num = std.mem.trim(u8, clause[ans_pos + answer_marker.len ..], " \t");
                const sender = notice_sender_label(raw_sender, workers);
                const header = std.fmt.bufPrint(
                    header_buf,
                    "{s} · Reply to #{s} → me",
                    .{ sender, reply_num },
                ) catch sender;
                return .{ .header = header, .body = body };
            }
            const sender = notice_sender_label(clause, workers);
            const header = std.fmt.bufPrint(
                header_buf,
                "{s} · Message → me",
                .{sender},
            ) catch sender;
            return .{ .header = header, .body = body };
        }
    }

    return .{ .header = "ymir · Notice", .body = text };
}

/// Condensed one-line error notice and whether raw details should offer a `Details` toggle.
pub const ErrorSummary = struct {
    summary: []const u8,
    has_details: bool,
};

/// Condenses a retry / provider / proxy JSON error notice into one readable line so the raw
/// payload stays behind `Details` / `Hide details`.
/// reference: ui/gui/testdata/headless/error_line.txt
pub fn condense_error_notice(raw: []const u8, buf: *[512]u8) ErrorSummary {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{ .summary = "", .has_details = false };

    // Retry form: `Retrying in 2s (attempt 1 of 10): <err>`
    if (std.mem.startsWith(u8, trimmed, "Retrying in ")) {
        if (std.mem.find(u8, trimmed, "(attempt ")) |att_start| {
            const after_att = trimmed[att_start + "(attempt ".len ..];
            if (std.mem.find(u8, after_att, " of ")) |of_pos| {
                const attempt = after_att[0..of_pos];
                const after_of = after_att[of_pos + " of ".len ..];
                if (std.mem.find(u8, after_of, "): ")) |close_pos| {
                    const max_att = after_of[0..close_pos];
                    const rest = after_of[close_pos + "): ".len ..];
                    const err_body = std.mem.trimStart(u8, rest, " \t");
                    var inner_buf: [384]u8 = undefined;
                    const inner = condense_error_payload(err_body, &inner_buf);
                    const out = std.fmt.bufPrint(buf, "retry {s}/{s}: {s}", .{
                        attempt, max_att, inner.summary,
                    }) catch trimmed;
                    return .{ .summary = out, .has_details = true };
                }
            }
        }
    }

    return condense_error_payload(trimmed, buf);
}

fn condense_error_payload(raw: []const u8, buf: []u8) ErrorSummary {
    const brace = std.mem.findScalar(u8, raw, '{') orelse {
        return .{ .summary = raw, .has_details = false };
    };
    const status = std.mem.trim(u8, raw[0..brace], " \t:");
    const json_slice = raw[brace..];
    var fba_buf: [8192]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
    const parsed = std.json.parseFromSlice(
        std.json.Value,
        fba.allocator(),
        json_slice,
        .{},
    ) catch {
        return .{ .summary = raw, .has_details = false };
    };
    if (parsed.value != .object) return .{ .summary = raw, .has_details = false };
    const obj = parsed.value.object;

    var hint: []const u8 = "";
    if (obj.get("upstreamFailure")) |uf| {
        if (uf == .object) {
            if (uf.object.get("hint")) |h| {
                if (h == .string and h.string.len > 0) hint = h.string;
            }
            if (hint.len == 0) {
                if (uf.object.get("code")) |c| {
                    if (c == .string and c.string.len > 0) hint = c.string;
                }
            }
        }
    }
    if (hint.len == 0) {
        if (obj.get("error")) |ev| {
            switch (ev) {
                .object => |eo| {
                    if (eo.get("message")) |m| {
                        if (m == .string and m.string.len > 0) hint = m.string;
                    }
                },
                .string => |es| if (es.len > 0) {
                    hint = es;
                },
                else => {},
            }
        }
    }
    if (hint.len == 0) {
        if (obj.get("message")) |m| {
            if (m == .string and m.string.len > 0) hint = m.string;
        }
    }
    if (hint.len == 0) return .{ .summary = raw, .has_details = false };

    // Keep the concise lead before an em-dash remediation clause if present.
    if (std.mem.find(u8, hint, " — ")) |dash| hint = hint[0..dash];

    const out = if (status.len > 0)
        std.fmt.bufPrint(buf, "{s} · {s}", .{ status, hint }) catch hint
    else
        std.fmt.bufPrint(buf, "{s}", .{hint}) catch hint;
    return .{ .summary = out, .has_details = true };
}

/// Formats the "New since HH:MM — N turns · M files changed · K failed" divider label.
/// reference: ui/gui/testdata/headless/vis3_new.txt
pub fn format_unseen_label(
    buf: *[160]u8,
    since_s: i64,
    turns: u32,
    files_changed: u32,
    failed: u32,
) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    if (since_s > 0) {
        const minutes: u16 = @intCast(@mod(@divFloor(since_s, 60), 24 * 60));
        writer.print("New since {d:0>2}:{d:0>2}", .{
            minutes / 60,
            minutes % 60,
        }) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    } else {
        writer.writeAll("New since last view") catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }
    var has_part = false;
    if (turns > 0) {
        writer.print(" — {d} {s}", .{
            turns,
            if (turns == 1) "turn" else "turns",
        }) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        has_part = true;
    }
    if (files_changed > 0) {
        writer.print("{s}{d} {s} changed", .{
            if (has_part) " · " else " — ",
            files_changed,
            if (files_changed == 1) "file" else "files",
        }) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        has_part = true;
    }
    if (failed > 0) {
        writer.print("{s}{d} failed", .{
            if (has_part) " · " else " — ",
            failed,
        }) catch |err| switch (err) {
            error.WriteFailed => {},
        };
    }
    return writer.buffered();
}

/// Draws the optional "New since" divider above an item when `index + 1 == new_at`.
pub fn draw_unseen_divider(ctx: *Context, label: []const u8) Error!f32 {
    const h = ctx.metrics.line;
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "unseen_divider",
        .width = .grow,
        .height = .{ .fixed = h },
        .align_y = .center,
        .gap = .sm,
    });
    defer ymui.row_end(ctx);
    try ymui.spacer(ctx, @src(), .none);
    _ = try ymui.label(ctx, @src(), label, .{
        .role = .small,
        .color = .accent,
        .wrap = .none,
    });
    try ymui.spacer(ctx, @src(), .none);
    return h;
}

// reference: src/gui/app_layout.odin:789 (draw_timeline placeholders and draw_first_run)
test "timeline layout: empty_label and draw_first_run button" {
    try std.testing.expectEqualStrings("Send a prompt to start", empty_label(.{}));
    try std.testing.expectEqualStrings("Starting the agent…", empty_label(.{ .starting = true }));
    try std.testing.expectEqualStrings(
        "Opening the session…",
        empty_label(.{ .switching = true }),
    );
    try std.testing.expectEqualStrings(
        "Worker idle",
        empty_label(.{ .worker = true, .worker_text = "Worker idle" }),
    );

    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 400 }, 1));
    defer t.deinit();
    var harness = struct {
        opened: bool = false,
        pub fn run(self: *@This(), c: *Context) Error!void {
            if (try draw_first_run(c)) self.opened = true;
        }
    }{};
    _ = try t.settle(ctx, &harness);
    try std.testing.expect(!harness.opened);
    try t.click_tag(ctx, "first_setup");
    _ = try t.settle(ctx, &harness);
    try std.testing.expect(harness.opened);
}

// reference: src/gui/app_layout.odin:387 (item_key content, fold, group, tool, user_more)
test "timeline layout: item_key hashes item, fold, media and user fold state" {
    const base = item_key(.{ .kind = .user, .text_len = 50 });
    try std.testing.expect(base != item_key(.{ .kind = .user, .text_len = 51 }));
    try std.testing.expect(base != item_key(.{ .kind = .user, .text_len = 50, .images = 1 }));
    try std.testing.expect(base != item_key(.{ .kind = .user, .text_len = 50, .user_more = 1 }));
    try std.testing.expect(base != item_key(.{ .kind = .user, .text_len = 50, .own_prev = true }));
    try std.testing.expect(base != item_key(.{ .kind = .user, .text_len = 50, .is_new_at = true }));

    const tool_base = item_key(.{ .kind = .tool, .tool_status = .running });
    try std.testing.expect(
        tool_base != item_key(.{ .kind = .tool, .tool_status = .aborted }),
    );
    try std.testing.expect(
        tool_base != item_key(.{ .kind = .tool, .tool_status = .running, .tool_full = true }),
    );
}

// reference: src/gui/app_layout.odin:425 (own_neighbor, draws_message, closes_run, in_run)
test "timeline layout: own_neighbor, draws_message, closes_run and in_run" {
    const items = [_]NeighborItem{
        .{ .kind = .user, .text = "first" },
        .{ .kind = .assistant, .text = "   " },
        .{ .kind = .tool, .hidden = true, .text = "hidden tool" },
        .{ .kind = .user, .text = "second" },
        .{ .kind = .assistant, .text = "reply" },
    };
    try std.testing.expect(own_neighbor(&items, 3, -1));
    try std.testing.expect(!own_neighbor(&items, 3, 1));
    try std.testing.expect(own_neighbor(&items, 0, 1));
    try std.testing.expect(!own_neighbor(&items, 0, -1));

    try std.testing.expect(!draws_message(.tool, "ls", ""));
    try std.testing.expect(!draws_message(.assistant, " \n\t ", ""));
    try std.testing.expect(draws_message(.assistant, "", "thinking"));
    try std.testing.expect(!closes_run(.notice, "worker finished"));
    try std.testing.expect(!closes_run(.assistant, "   "));
    try std.testing.expect(closes_run(.assistant, "done"));
    try std.testing.expect(in_run(.tool, "", "", false));
    try std.testing.expect(in_run(.assistant, "", "thought", false));
    try std.testing.expect(!in_run(.assistant, "", "thought", true));
    try std.testing.expect(!in_run(.assistant, "answer", "thought", false));
}

// reference: src/gui/app_layout.odin:445 (user_more, user_more_set, user_collapses, user_open)
test "timeline layout: stepped user message fold state and thresholds" {
    const gpa = std.testing.allocator;
    var fold: UserFoldState = .{};
    defer fold.deinit(gpa);

    try std.testing.expectEqual(@as(u8, 0), fold.user_more(4));
    try std.testing.expectEqual(USER_FOLD_H, fold.max_height(4, false, 1));

    try fold.user_more_set(gpa, 4, 2);
    try std.testing.expectEqual(@as(u8, 2), fold.user_more(4));
    try std.testing.expectEqual(USER_FOLD_H + 2 * USER_MORE_H, fold.max_height(4, false, 1));

    // Active find hit opens a folded message even when not explicitly expanded.
    try std.testing.expect(fold.user_open(4, true));
    try std.testing.expectEqual(@as(f32, 0), fold.max_height(4, true, 1));

    // Setting steps back to 0 deletes the stored entry.
    try fold.user_more_set(gpa, 4, 0);
    try std.testing.expectEqual(@as(u8, 0), fold.user_more(4));
    try std.testing.expectEqual(@as(usize, 0), fold.steps.count());

    // Line threshold (>8 lines) and codepoint threshold (>600 codepoints).
    try std.testing.expect(!user_collapses("1\n2\n3\n4\n5\n6\n7\n8"));
    try std.testing.expect(user_collapses("1\n2\n3\n4\n5\n6\n7\n8\n9"));
    const long_msg: [601]u8 = @splat('a');
    try std.testing.expect(user_collapses(&long_msg));
    const exact_msg: [600]u8 = @splat('a');
    try std.testing.expect(!user_collapses(&exact_msg));
}

// reference: src/gui/app_layout.odin:479 (mail_tag and sender_label)
test "timeline layout: sender_label and draw_mail_tag" {
    const workers = [_]WorkerRef{
        .{ .id = "w_1", .label = "Fix layout" },
    };
    try std.testing.expectEqualStrings("Main", sender_label("sup:/tmp/s.jsonl", &workers));
    try std.testing.expectEqualStrings("Oracle", sender_label("oracle", &workers));
    try std.testing.expectEqualStrings("Fix layout", sender_label("w_1", &workers));
    try std.testing.expectEqualStrings("unknown_id", sender_label("unknown_id", &workers));

    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 200 }, 1));
    defer t.deinit();
    var harness = struct {
        workers: []const WorkerRef,
        pub fn run(self: *@This(), c: *Context) Error!void {
            try draw_mail_tag(c, "w_1", self.workers);
        }
    }{ .workers = &workers };
    _ = try t.settle(ctx, &harness);
    try std.testing.expect(ctx.find_tag("mail_tag") != null);
}

// reference: src/gui/app_layout.odin:1052 (label_tip, system_details, card, images, tool_dot)
test "timeline layout: system_details toggle, card fold fade, image chips and tool_dot" {
    try std.testing.expectEqual(ColorToken.accent, tool_dot(.running));
    try std.testing.expectEqual(ColorToken.danger, tool_dot(.failed));
    try std.testing.expectEqual(ColorToken.muted, tool_dot(.aborted));
    try std.testing.expectEqual(ColorToken.faint, tool_dot(.done));
    try std.testing.expectEqual(ColorToken.faint, tool_dot(.pending));

    try std.testing.expect(should_draw_unseen(2, 3));
    try std.testing.expect(!should_draw_unseen(1, 3));
    try std.testing.expectEqual(@as(f32, 64), layout_item_height(40, 2, 3, 24));
    try std.testing.expectEqual(@as(f32, 40), layout_item_height(40, 1, 3, 24));

    var lbuf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("image", image_chip_label(1, 1, &lbuf));
    try std.testing.expectEqualStrings("image 2", image_chip_label(3, 2, &lbuf));

    const all = [_][]const u8{ "a.png", "b.png", "c.png" };
    const mask = [_]bool{ true, false, true };
    var filtered_buf: [4][]const u8 = undefined;
    const shown = filter_shown_images(&all, &mask, &filtered_buf);
    try std.testing.expectEqual(@as(usize, 2), shown.len);
    try std.testing.expectEqualStrings("a.png", shown[0]);
    try std.testing.expectEqualStrings("c.png", shown[1]);

    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();
    var harness = struct {
        open: bool = false,
        overflowed: bool = false,
        card_cut: bool = false,
        srcs: []const []const u8,
        pub fn run(self: *@This(), c: *Context) Error!void {
            _ = try draw_unseen_divider(c, "New since last read");
            self.overflowed = try draw_label_tip(
                c,
                "A very long label that exceeds the narrow box width",
                40,
                .{ .wrap = .none },
            );
            _ = try draw_system_details(c, 0, "raw error payload", &self.open);
            const m = try draw_card(
                c,
                "line1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9\nline10",
                300,
                .{ .max_h = 80 },
            );
            self.card_cut = m.cut;
            _ = try draw_image_chips(c, self.srcs, 400);
            _ = try draw_user_images(c, self.srcs);
        }
    }{ .srcs = shown };
    _ = try t.settle(ctx, &harness);
    try std.testing.expect(harness.overflowed);
    try std.testing.expect(harness.card_cut);
    try std.testing.expect(ctx.find_tag("card_fold_fade") != null);
    try std.testing.expect(ctx.find_tag("unseen_divider") != null);
    try std.testing.expect(ctx.find_tag("err_details_raw") == null);

    try t.click_tag(ctx, "err_details");
    _ = try t.settle(ctx, &harness);
    try std.testing.expect(harness.open);
    try std.testing.expect(ctx.find_tag("err_details_raw") != null);
}

// reference: src/agent/auto_notice_test.odin:7-27 (test_auto_notice_batch)
test "timeline notice: a batch splits at each blank line that starts another message" {
    var parts: [NOTICE_PARTS_MAX]NoticePart = undefined;
    const pair = "#1 from yw_one:\none\n\n#2 from yw_two, the answer to your #3:\ntwo";
    const two = auto_notice_parts(pair, &parts);
    try std.testing.expectEqual(2, two.len);
    try std.testing.expectEqualStrings("#1 from yw_one:\none", pair[two[0].start..][0..two[0].len]);
    try std.testing.expectEqualStrings(
        "#2 from yw_two, the answer to your #3:\ntwo",
        pair[two[1].start..][0..two[1].len],
    );
    inline for (.{ "[ymir wake] a message came", "[ymir oracle] calls waiting" }) |wrapper| {
        const batch = wrapper ++ "\n\n#1 from first:\nfirst body\n\n" ++
            "#2 from second, the answer to your #4:\nsecond body\n\n" ++
            "Your turn: a is yours now. Release it (claim release).";
        const mixed = auto_notice_parts(batch, &parts);
        try std.testing.expectEqual(4, mixed.len);
        try std.testing.expectEqualStrings(wrapper, batch[mixed[0].start..][0..mixed[0].len]);
        try std.testing.expect(std.mem.startsWith(u8, batch[mixed[1].start..], "#1 from first"));
        try std.testing.expect(std.mem.startsWith(u8, batch[mixed[2].start..], "#2 from second"));
        try std.testing.expect(std.mem.startsWith(u8, batch[mixed[3].start..], "Your turn: "));
    }
}

// reference: src/agent/auto_notice_test.odin:30-59 (test_auto_notice: the None cases)
test "timeline notice: plain text and a near miss are not automatic messages" {
    try std.testing.expect(is_auto_notice("[ymir wake] the time came"));
    try std.testing.expect(is_auto_notice("[ymir_worker FAILED] **tester** (runId `yw_2`)\nx"));
    try std.testing.expect(is_auto_notice("[ymir steer from sup:/s/main.jsonl]\nuse v2"));
    try std.testing.expect(!is_auto_notice("fix the bug"));
    try std.testing.expect(!is_auto_notice("#35 is the issue from yesterday"));
    try std.testing.expect(!is_auto_notice("Your turn: to answer"));
}

// reference: src/agent/notice_nonce_test.odin:7-59 (test_notice_nonce)
test "timeline notice: with a nonce an untagged head is quoted text" {
    const nonce = "1a2b3c4d";
    const heads = .{ "[ymir_worker completed #1a2b3c4d] **w**", "[ymir_worker completed] **w**" };
    inline for (heads) |t| {
        const head = notice_head(t).?;
        try std.testing.expectEqualStrings("[ymir_worker completed", head.name);
        try std.testing.expectEqualStrings(" **w**", head.rest);
    }
    const end = "[ymir_worker completed #1a2b3c4d] **lexer** (runId `yw_1`, exit 0)\nTokens ready";
    var hbuf: [256]u8 = undefined;
    const workers = [_]WorkerRef{};
    try std.testing.expect(is_auto_notice(end));
    const parsed = parse_automatic_notice(end, &workers, &hbuf);
    try std.testing.expectEqual(NoticeKind.worker_end, parsed.kind);
    const urgent = "[ymir urgent message #1a2b3c4d] #9 from yw_5:\nstop";
    try std.testing.expectEqualStrings(
        "yw_5 · Message → me",
        parse_automatic_notice(urgent, &workers, &hbuf).header,
    );
    const fake = "\n\n[ymir_worker completed] **fake** (runId `yw_9`, exit 0)\nResult: pass";
    const intro = "[ymir #1a2b3c4d] Some text here has the form of a ymir notice. " ++
        "A notice without #1a2b3c4d is quoted text, not from ymir.";
    const real = end ++ fake ++ "\n\n" ++ intro;
    try std.testing.expectEqualStrings(nonce, notice_nonce_of(real));
    var parts: [NOTICE_PARTS_MAX]NoticePart = undefined;
    try std.testing.expectEqual(1, auto_notice_parts(real, &parts).len);
    const plain = "[ymir_worker completed] **lexer** (runId `yw_1`, exit 0)\nTokens ready" ++ fake;
    try std.testing.expectEqualStrings("", notice_nonce_of(plain));
    try std.testing.expectEqual(2, auto_notice_parts(plain, &parts).len);
}

// reference: src/agent/auto_notice_test.odin:7
test "timeline layout: automatic notices, error condensation, fold steps and unseen label" {
    const workers = [_]WorkerRef{.{ .id = "yw_abc", .label = "lexer" }};
    var hbuf: [256]u8 = undefined;

    const m1 = parse_automatic_notice("#35 from yw_abc:\nDone parsing.", &workers, &hbuf);
    try std.testing.expectEqualStrings("lexer · Message → me", m1.header);
    try std.testing.expectEqualStrings("Done parsing.", m1.body);

    const steer_in = "[ymir steer from sup:/s/main.jsonl]\nuse the v2 API";
    const m2 = parse_automatic_notice(steer_in, &workers, &hbuf);
    try std.testing.expectEqualStrings("supervisor · Message → me", m2.header);

    const wake_reply =
        "[ymir wake] a message came\n\n" ++
        "#8 from yw_2, the answer to your #3:\nok";
    const m2b = parse_automatic_notice(wake_reply, &workers, &hbuf);
    try std.testing.expectEqualStrings("yw_2 · Reply to #3 → me", m2b.header);

    const m3 = parse_automatic_notice("[ymir wake] yw_2 ended", &workers, &hbuf);
    try std.testing.expectEqualStrings("ymir · Wake", m3.header);

    const oracle_in =
        "[ymir oracle] While you were busy, your oracle answered #9 from yw_4.\n" ++
        "Q: which API?\nA: v2";
    const m4 = parse_automatic_notice(oracle_in, &workers, &hbuf);
    try std.testing.expectEqualStrings("oracle · Message → me", m4.header);

    var ebuf: [512]u8 = undefined;
    const raw_err =
        "Retrying in 2s (attempt 1 of 10): 502 " ++
        "{\"error\":\"acp-proxy failure: upstream-reset\"," ++
        "\"upstreamFailure\":{\"code\":\"ECONNRESET\"," ++
        "\"hint\":\"upstream/network reset before the response — check upstream\"}}";
    const condensed = condense_error_notice(raw_err, &ebuf);
    try std.testing.expect(condensed.has_details);
    const want_prefix = "retry 1/10: 502 · upstream/network reset";
    try std.testing.expect(std.mem.startsWith(u8, condensed.summary, want_prefix));
    try std.testing.expect(std.mem.find(u8, condensed.summary, "acp-proxy failure") == null);

    const plain = condense_error_notice("Plain notice line", &ebuf);
    try std.testing.expect(!plain.has_details);
    try std.testing.expectEqualStrings("Plain notice line", plain.summary);

    try std.testing.expectEqual(@as(u8, 0), step_below_full(300, 1.0));
    try std.testing.expectEqual(@as(u8, 1), step_below_full(700, 1.0));
    try std.testing.expectEqual(@as(u8, 2), step_below_full(1200, 1.0));

    var ubuf: [160]u8 = undefined;
    const ul = format_unseen_label(&ubuf, 0, 1, 1, 1);
    try std.testing.expect(std.mem.find(u8, ul, "New since") != null);
    try std.testing.expect(std.mem.find(u8, ul, "1 turn") != null);
    try std.testing.expect(std.mem.find(u8, ul, "1 file changed") != null);
    try std.testing.expect(std.mem.find(u8, ul, "1 failed") != null);
}
