//! Timeline layout helpers matching the reference timeline composition rules:
//! empty/first-run placeholders, item layout keys, adjacent user-message grouping, stepped
//! user-message folding, mail sender tags, overflow tooltips, notice raw-error details,
//! wrapped text/fade cards, right-aligned user image strips/chips, tool status dots, and
//! unseen-divider item layout.

const std = @import("std");
const ymui = @import("ymui");

const Allocator = std.mem.Allocator;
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
    _ = try ymui.column_begin(ctx, @src(), .{
        .tag = "first_run",
        .width = .grow,
        .align_x = .center,
        .gap = .md,
    });
    defer ymui.column_end(ctx);
    _ = try ymui.label(
        ctx,
        @src(),
        "No model provider is set up yet: add an API key or sign in first",
        .{ .color = .text, .wrap = .none },
    );
    return try ymui.button(ctx, @src(), "Set up a provider", .{
        .tag = "first_setup",
        .style = .filled,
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
    const id = try ymui.row_begin(ctx, @src(), .{
        .tag = "mail_tag",
        .gap = .xs,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), text, .{
        .role = .small,
        .color = .accent,
        .wrap = .none,
    });
    ymui.row_end(ctx);
    try ymui.tooltip(ctx, id, tip, .above);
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
        try ymui.tooltip(ctx, id, text, .above);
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
    const clicked = try ymui.button(ctx, @src(), label, .{
        .tag = "err_details",
        .style = .subtle,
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
pub fn draw_image_chips(
    ctx: *Context,
    srcs: []const []const u8,
    max_width: f32,
) Error!?ImageChipAction {
    if (srcs.len == 0) return null;
    _ = try ymui.row_begin(ctx, @src(), .{
        .tag = "image_chips",
        .width = .grow,
        .gap = .xs,
    });
    defer ymui.row_end(ctx);
    try ymui.spacer(ctx, @src(), .none);

    var remaining = max_width;
    var action: ?ImageChipAction = null;
    var i: usize = srcs.len;
    while (i > 0) {
        i -= 1;
        var lbuf: [32]u8 = undefined;
        const label = image_chip_label(srcs.len, i + 1, &lbuf);
        const chip_w = ctx.text_size(.small, label).width + 24;
        if (chip_w > remaining) break;
        remaining -= chip_w + 6;
        const id = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = i },
            .tag = "image_chip",
            .padding = .xs,
            .fill = .surface,
            .border = .thin,
            .border_color = .border,
            .radius = .pill,
        });
        _ = try ymui.label(ctx, @src(), label, .{
            .role = .small,
            .color = .muted,
            .wrap = .none,
        });
        ymui.row_end(ctx);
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
