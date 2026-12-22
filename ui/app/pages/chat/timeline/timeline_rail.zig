//! The timeline minimap rail: one strip per user message at the left of the timeline column,
//! a card with the prompt and its reply for the message under the pointer, and a click that
//! brings that message to the top of the view.
//! reference: src/gui/app_rail.odin, src/rail/rail.odin, src/rail/preview.odin (a0301b53d)

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Context = titan.Context;
const Rect = titan.metrics.Rect;
const ColorToken = titan.command.ColorToken;
const TextRole = titan.metrics.TextRole;
const Timeline = ymir_client.timeline.Timeline;

pub const Error = titan.context.Error || Allocator.Error;

// Logical px (app_rail.odin:14-23).
/// Between strips while they fit.
const SPACING: f32 = 8;
/// Of the timeline's height that the strip box leaves free.
const MARGIN: f32 = 160;
/// The strip box's left edge, from the timeline's.
const LEFT: f32 = 12;
/// A strip at full width (the active one); the others are a share of it (`scale_of`).
const STRIP_W: f32 = 24;
/// The pointer area's width (less when the room left of the column is narrower).
const HIT_MAX: f32 = 40;
/// The pointer area's width while a card shows: the pointer can travel to the card.
const HIT_OPEN: f32 = 352;
/// Narrower pointer area: no previous / next turn buttons (app_rail.odin:20).
const NAV_REACH: f32 = 14;
/// Side of the previous / next turn chevron buttons (app_rail.odin:21).
const NAV: f32 = titan.IconButton.DEFAULT_SIDE;
/// The card's left edge, from the strip box's.
const CARD_X: f32 = 32;
const CARD_W: f32 = 320;
/// Fewer user messages and there is no rail (rail.odin:9).
pub const MIN_ITEMS: u32 = 2;
/// The closest strips come (2 px strip + 3 px gap): more messages share strips (rail.odin:24).
const MIN_GAP: f32 = 5;
/// The bytes of a message that the card reads (preview.odin:7).
pub const PREVIEW_BYTES: u32 = 1500;
/// The reply lines that the card shows (app_rail.odin:245).
const REPLY_LINES_MAX: u32 = 3;
/// The card text when a prompt has no plain text (i18n.odin:1809).
const USER_LABEL = "User message";
/// Tooltips and accessible labels for the turn chevrons (i18n.odin:1807-1808).
const PREV_LABEL = "Previous turn";
const NEXT_LABEL = "Next turn";

pub const Rail = struct {
    /// The message + 1 under the pointer (its card shows); 0: none.
    active: u32 = 0,
    /// The last frame's card: the pointer over it keeps it open.
    card: ?Rect = null,
    /// The row of each user message with text, ascending.
    users: std.ArrayList(u32) = .empty,
    /// The timeline revision that `users` matches: a timeline takes a new one at each change
    /// of a row, a clear and a page of older rows. Null: build `users` again.
    users_revision: ?u32 = null,

    pub fn deinit(rail: *Rail, gpa: Allocator) void {
        rail.users.deinit(gpa);
        rail.* = undefined;
    }

    pub fn reset(rail: *Rail) void {
        rail.active = 0;
        rail.card = null;
    }

    /// Another timeline shows: `users` is built again.
    pub fn forget(rail: *Rail) void {
        rail.users.clearRetainingCapacity();
        rail.users_revision = null;
    }

    /// The rows of the user messages with text, built again only when the timeline changed.
    pub fn sync_users(rail: *Rail, gpa: Allocator, timeline: *const Timeline) Error![]const u32 {
        if (rail.users_revision == timeline.revision) return rail.users.items;
        rail.users_revision = null;
        rail.users.clearRetainingCapacity();
        for (0..timeline.row_count()) |index| {
            const row = timeline.row(@intCast(index));
            if (row.kind != .user_message) continue;
            if (std.mem.trim(u8, row.body, " \t\r\n").len == 0) continue;
            try rail.users.append(gpa, @intCast(index));
        }
        rail.users_revision = timeline.revision;
        return rail.users.items;
    }
};

pub const Input = struct {
    timeline: *const Timeline,
    /// The timeline's box.
    area: Rect,
    /// The left edge of the message column.
    left: f32,
    /// The rows of the first and the last line in view.
    first_row: u32,
    last_row: u32,
    /// The user turned the rail off (Settings, Outline).
    hidden: bool = false,
};

/// Draws the rail over the timeline. Returns the row of the message that a click picked.
/// reference: src/gui/app_rail.odin:53-178 (`draw_rail`; the transitions jump to their end)
pub fn draw(rail: *Rail, gpa: Allocator, ctx: *Context, input: Input) Error!?u32 {
    const scale = ctx.metrics.line / 20;
    const area = input.area;
    const users: []const u32 = if (input.hidden) &.{} else try rail.sync_users(gpa, input.timeline);
    const n: u32 = @intCast(users.len);
    const gutter = input.left - area.x;
    const hit_w = @min(HIT_MAX, @floor(gutter / scale) - LEFT) * scale;
    if (input.hidden or hit_w <= 0 or n < MIN_ITEMS) {
        rail.reset();
        return null;
    }
    const n_f: f32 = @floatFromInt(n - 1);
    const h = @max(@min(n_f * SPACING * scale, area.height - MARGIN * scale), scale);
    const box: Rect = .{
        .x = @round(area.x + LEFT * scale),
        .y = @round(area.y + (area.height - h) / 2),
        .width = hit_w,
        .height = h,
    };
    const m = strips(n, h, MIN_GAP * scale);
    const nav_side = NAV * scale;
    const nav_x = @round(box.x + 4 * scale - nav_side / 2);
    const show_nav = hit_w >= NAV_REACH * scale;
    const prev_box: Rect = .{
        .x = nav_x,
        .y = @round(box.y - 2 * scale - nav_side),
        .width = nav_side,
        .height = nav_side,
    };
    const next_box: Rect = .{
        .x = nav_x,
        .y = @round(box.y + h + 2 * scale),
        .width = nav_side,
        .height = nav_side,
    };
    const hit: Rect = .{
        .x = box.x,
        .y = box.y - 4 * scale,
        .width = if (rail.active > 0) HIT_OPEN * scale else hit_w,
        .height = h + 8 * scale,
    };
    _ = try titan.Overlay.new()
        .layer(.menu)
        .origin(.{ .x = hit.x, .y = hit.y })
        .shadow(false)
        .card(.{ .padding = .none, .fill = .none, .border = .none, .radius = .none })
        .begin(ctx, @src());
    const id = try ctx.make_id(@src(), .none);
    const interaction = try titan.element.interact(ctx, @src(), id, .{ .tab = null });
    const free = ctx.capture == .none or ctx.capture == id;
    const over_card = free and rail.active > 0 and rail.active <= n and
        if (rail.card) |card| ctx.pointer_in(card) else false;
    const over_nav = show_nav and (ctx.pointer_in(prev_box) or ctx.pointer_in(next_box));
    const in_hit = free and !over_card and !over_nav and ctx.pointer_in(hit);
    const act: ?u32 = if (over_card)
        rail.active - 1
    else if (in_hit)
        hover(ctx.pointer_tracked(hit).y, box.y, h, n, m)
    else
        null;

    try titan.element.box_open(ctx, id, .{
        .tag = "rail",
        .direction = .column,
        .width = .{ .fixed = hit.width },
        .height = .{ .fixed = hit.height },
    });
    // Each strip sits under a spacer that takes it down to its place in the box.
    var cursor: f32 = 0;
    // The messages on screen light their strips; else the one being read.
    const shown = visible(users, input.first_row, input.last_row);
    const current_message = current(users, input.first_row, input.last_row);
    const active_strip: ?u32 = if (act) |a| bucket_of(a, n, m) else null;
    for (0..m) |strip_index| {
        const j: u32 = @intCast(strip_index);
        const holds = bucket(j, n, m);
        var lit = false;
        for (holds.lo..holds.hi) |index| {
            const k: u32 = @intCast(index);
            if (k >= shown.lo and k < shown.hi) lit = true;
            if (shown.lo == shown.hi and current_message == k) lit = true;
        }
        const distance: ?u32 = if (active_strip) |a| @max(a, j) - @min(a, j) else null;
        const place: Rect = .{
            .x = 0,
            .y = strip_y(j, m, box.y, h, scale) - hit.y,
            .width = STRIP_W * scale * scale_of(distance),
            .height = 2 * scale,
        };
        const alpha: u8 = if (active_strip == j) 153 else 64;
        try spacer(ctx, j, @max(0, place.y - cursor));
        try strip(ctx, j, place, faded(ctx, .muted, alpha), lit, faded(ctx, .strong, 140));
        cursor = @max(cursor, place.y) + place.height;
    }
    titan.element.box_end(ctx);
    titan.Overlay.end(ctx);

    var go: ?u32 = null;
    if (interaction.fired() and in_hit) {
        if (act) |a| go = users[a];
    }
    // Prev / next turn chevrons centred 4 px right of box.x, 2 px above / below the strip box
    // (app_rail.odin:117-137).
    if (show_nav) {
        const prev_row: ?u32 = if (current_message) |cur|
            (if (cur > 0) users[cur - 1] else null)
        else
            null;
        const next_row: ?u32 = if (current_message) |cur|
            (if (cur + 1 < n) users[cur + 1] else null)
        else
            null;
        if (try draw_nav_button(
            ctx,
            0,
            prev_box,
            .chevron_up,
            "rail_prev",
            PREV_LABEL,
            prev_row != null,
        )) go = prev_row;
        if (try draw_nav_button(
            ctx,
            1,
            next_box,
            .chevron_down,
            "rail_next",
            NEXT_LABEL,
            next_row != null,
        )) go = next_row;
    }
    rail.active = if (act) |a| a + 1 else 0;
    rail.card = null;
    if (act) |a| rail.card = try draw_card(ctx, input.timeline, users, a, box, area, m);
    return go;
}

/// One previous/next turn chevron button floating at `rect` (`app_rail.odin:118-136`).
fn draw_nav_button(
    ctx: *Context,
    key: u32,
    rect: Rect,
    icon: titan.command.Icon,
    tag: []const u8,
    label: []const u8,
    enabled: bool,
) Error!bool {
    _ = try titan.Overlay.new()
        .layer(.menu)
        .origin(.{ .x = rect.x, .y = rect.y })
        .shadow(false)
        .card(.{
            .key = .{ .number = key },
            .padding = .none,
            .fill = .none,
            .border = .none,
            .radius = .none,
        })
        .begin(ctx, @src());
    defer titan.Overlay.end(ctx);
    return titan.IconButton.button(ctx, @src(), icon, .{
        .key = .{ .number = key },
        .tag = tag,
        .accessible_label = label,
        .shape = .fixed,
        .side = rect.width,
        .radius = .chip,
        .icon_size = .normal,
        .tooltip_text = label,
        .tab = false,
        .disabled = !enabled,
        .hover_reveal = true,
    });
}

/// The card for user message `u`: the prompt on one line, the turn's last reply in up to three
/// lines below it; right of the strips, centred on the strip (the first top-aligned, the last
/// bottom-aligned), kept inside `area`. Returns the card's box.
/// reference: src/gui/app_rail.odin:220-271 (`draw_rail_card`)
fn draw_card(
    ctx: *Context,
    timeline: *const Timeline,
    users: []const u32,
    u: u32,
    box: Rect,
    area: Rect,
    m: u32,
) Error!?Rect {
    const scale = ctx.metrics.line / 20;
    const row = users[u];
    const end: u32 = if (u + 1 < users.len) users[u + 1] else timeline.row_count();
    var reply_body: []const u8 = "";
    for (row + 1..end) |index| {
        const item = timeline.row(@intCast(index));
        if (item.kind == .agent_message and item.body.len > 0) reply_body = item.body;
    }
    var prompt_bytes: [PREVIEW_BYTES]u8 = undefined;
    var reply_bytes: [PREVIEW_BYTES]u8 = undefined;
    const prompt = plain(timeline.row(row).body, PREVIEW_BYTES, &prompt_bytes);
    const reply = plain(reply_body, PREVIEW_BYTES, &reply_bytes);

    const pad = 12 * scale;
    const line_h = 20 * scale;
    const x = box.x + CARD_X * scale;
    const w = @min(CARD_W * scale, area.x + area.width - x - 8 * scale);
    if (w < 80 * scale) return null;
    const text_w = w - 2 * pad;
    var starts: [REPLY_LINES_MAX]usize = undefined;
    var k: u32 = 0;
    var at: usize = 0;
    while (k < REPLY_LINES_MAX and at < reply.len) : (k += 1) {
        starts[k] = at;
        at = line_end(ctx, .ui, reply, at, text_w);
        while (at < reply.len and reply[at] == ' ') at += 1;
    }
    const k_f: f32 = @floatFromInt(k);
    const card_h = 2 * pad + line_h + if (k > 0) 4 * scale + k_f * line_h else 0;
    const n: u32 = @intCast(users.len);
    const j = bucket_of(u, n, m);
    const anchor = box.y + frac(j, m) * box.height;
    var y = anchor - card_h / 2;
    if (j == 0) y = anchor;
    if (j == m - 1 and j > 0) y = anchor - card_h;
    y = @round(std.math.clamp(y, area.y + 4 * scale, area.y + area.height - card_h - 4 * scale));
    const card: Rect = .{ .x = x, .y = y, .width = w, .height = card_h };

    _ = try titan.Overlay.new()
        .layer(.menu)
        .origin(.{ .x = x, .y = y })
        .card(.{
            .tag = "rail_card",
            .width = .{ .fixed = w },
            .height = .{ .fixed = card_h },
            .direction = .column,
            .padding = .none,
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .overlay_border = true,
            .radius = .card,
        })
        .begin(ctx, @src());
    var fit_bytes: [PREVIEW_BYTES + 3]u8 = undefined;
    const prompt_text = if (prompt.len > 0) prompt else USER_LABEL;
    const title = fit_line(ctx, .medium, prompt_text, text_w, &fit_bytes);
    try spacer(ctx, 0, pad);
    try place_label(ctx, 0, title, pad, .{ .width = text_w, .height = line_h }, .medium, .strong);
    if (k > 0) try spacer(ctx, 1, 4 * scale);
    for (0..k) |index| {
        // The last line takes the rest: it ends with an ellipsis when the reply goes on.
        const line_last = index + 1 == k;
        const stop = if (line_last) reply.len else starts[index + 1];
        const piece = std.mem.trimEnd(u8, reply[starts[index]..stop], " ");
        const shown = if (line_last) fit_line(ctx, .ui, piece, text_w, &fit_bytes) else piece;
        try place_label(ctx, @intCast(index + 1), shown, pad, .{
            .width = text_w,
            .height = line_h,
        }, .ui, .muted);
    }
    titan.Overlay.end(ctx);
    return card;
}

/// An empty box `height` high in a column.
fn spacer(ctx: *Context, key: u32, height: f32) Error!void {
    if (height <= 0) return;
    var tree = titan.elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, titan.elements.div().key(key).h(.{ .fixed = height }));
}

/// A 2 px strip of `place`'s size in `color`; a lit strip has `lit_color` over it.
fn strip(
    ctx: *Context,
    j: u32,
    place: Rect,
    color: titan.command.Rgba,
    lit: bool,
    lit_color: titan.command.Rgba,
) Error!void {
    const declaration = titan.element.box_declaration(ctx, .{
        .width = .{ .fixed = place.width },
        .height = .{ .fixed = place.height },
        .fill = .muted,
        .radius = .pill,
    });
    const id = try ctx.make_id(@src(), .{ .number = j });
    try ctx.open(id, declaration, .{
        .color = .muted,
        .radius = .pill,
        .fill_override = color,
        .tag = try ctx.add_tag(id, "rail_strip"),
    });
    if (lit) {
        const lit_id = try ctx.make_id(@src(), .{ .number = j });
        try ctx.open(lit_id, declaration, .{
            .color = .strong,
            .radius = .pill,
            .fill_override = lit_color,
            .tag = try ctx.add_tag(lit_id, "rail_lit"),
        });
        ctx.close();
    }
    ctx.close();
}

/// One line of text of `size`, `left` from the card's edge.
fn place_label(
    ctx: *Context,
    key: u32,
    text: []const u8,
    left: f32,
    size: titan.metrics.Size,
    role: TextRole,
    color: ColorToken,
) Error!void {
    var declaration = titan.element.box_declaration(ctx, .{
        .width = .{ .fixed = size.width + left },
        .height = .{ .fixed = size.height },
        .clip_x = true,
    });
    declaration.layout.padding.left = @intFromFloat(@round(left));
    const id = try ctx.make_id(@src(), .{ .number = key });
    try ctx.open(id, declaration, .{});
    _ = try titan.label(ctx, @src(), text, .{
        .key = .{ .number = key },
        .role = role,
        .color = color,
        .wrap = .none,
    });
    ctx.close();
}

/// The theme's `token` at `alpha`.
fn faded(ctx: *const Context, token: ColorToken, alpha: u8) titan.command.Rgba {
    const base = ctx.rgba_of(token);
    return .{
        .r = @intFromFloat(@round(std.math.clamp(base.r, 0, 255))),
        .g = @intFromFloat(@round(std.math.clamp(base.g, 0, 255))),
        .b = @intFromFloat(@round(std.math.clamp(base.b, 0, 255))),
        .a = alpha,
    };
}

/// The end of the line from `start` that fits `width`: at a space while words fit, else at
/// the last character that fits.
fn line_end(ctx: *const Context, role: TextRole, text: []const u8, start: usize, width: f32) usize {
    assert(start < text.len);
    var end = start;
    var at = start;
    while (at < text.len) {
        var next = at;
        while (next < text.len and text[next] == ' ') next += 1;
        while (next < text.len and text[next] != ' ') next += 1;
        if (ctx.text_size(role, text[start..next]).width > width) break;
        end = next;
        at = next;
    }
    if (end > start) return end;
    // One word wider than the line: cut it at the last character that fits.
    end = start + (std.unicode.utf8ByteSequenceLength(text[start]) catch 1);
    while (end < text.len) {
        const size = std.unicode.utf8ByteSequenceLength(text[end]) catch 1;
        if (ctx.text_size(role, text[start..@min(text.len, end + size)]).width > width) break;
        end = @min(text.len, end + size);
    }
    return @min(end, text.len);
}

/// `text` on one line of `width`: cut with an ellipsis when it is wider.
fn fit_line(
    ctx: *const Context,
    role: TextRole,
    text: []const u8,
    width: f32,
    out: []u8,
) []const u8 {
    const ellipsis = "…";
    if (ctx.text_size(role, text).width <= width) return text;
    assert(out.len >= text.len + ellipsis.len);
    var low: usize = 0;
    var high: usize = text.len;
    while (low < high) {
        var middle = low + (high - low + 1) / 2;
        while (middle > 0 and middle < text.len and text[middle] & 0xC0 == 0x80) middle -= 1;
        if (middle <= low) break;
        @memcpy(out[0..middle], text[0..middle]);
        @memcpy(out[middle..][0..ellipsis.len], ellipsis);
        if (ctx.text_size(role, out[0 .. middle + ellipsis.len]).width <= width) {
            low = middle;
        } else high = middle - 1;
    }
    const kept = std.mem.trimEnd(u8, text[0..low], " ");
    @memcpy(out[0..kept.len], kept);
    @memcpy(out[kept.len..][0..ellipsis.len], ellipsis);
    return out[0 .. kept.len + ellipsis.len];
}

/// Where message `i` of `n` sits on the strip box, 0 (top) to 1 (bottom) (rail.odin:18-22).
pub fn frac(i: u32, n: u32) f32 {
    if (n <= 1) return 0;
    const at: f32 = @floatFromInt(@min(i, n - 1));
    return at / @as(f32, @floatFromInt(n - 1));
}

/// The strips that `n` messages get on a box `h` high when strips are at least `gap` apart:
/// one per message while they fit (rail.odin:27-31).
pub fn strips(n: u32, h: f32, gap: f32) u32 {
    if (n <= 1 or gap <= 0) return n;
    const fit: u32 = @intFromFloat(@min(@max(h, 0) / gap, @as(f32, @floatFromInt(n))));
    return std.math.clamp(fit + 1, 1, n);
}

/// The strip that message `k` of `n` falls in, with `m` strips (rail.odin:34-37).
pub fn bucket_of(k: u32, n: u32, m: u32) u32 {
    if (n == 0 or m == 0) return 0;
    return @min(k, n - 1) * m / n;
}

pub const Range = struct { lo: u32, hi: u32 };

/// The messages that strip `j` of `m` holds (never empty while m <= n) (rail.odin:40-43).
pub fn bucket(j: u32, n: u32, m: u32) Range {
    if (m == 0) return .{ .lo = 0, .hi = n };
    return .{ .lo = (j * n + m - 1) / m, .hi = ((j + 1) * n + m - 1) / m };
}

/// Strip `j` of `m`'s top edge on a box from `top`, `h` high: the 2 px strip is centred on its
/// place, pixel-snapped (rail.odin:46-49).
pub fn strip_y(j: u32, m: u32, top: f32, h: f32, scale: f32) f32 {
    return @round(top + frac(j, m) * h - scale);
}

/// The message under the pointer at `y`: the strip nearest `y` first, then the message of that
/// strip nearest `y` (rail.odin:51-57).
pub fn hover(y: f32, top: f32, h: f32, n: u32, m: u32) ?u32 {
    if (n == 0) return null;
    const holds = bucket(index_at(y, top, h, m) orelse 0, n, m);
    return std.math.clamp(index_at(y, top, h, n).?, holds.lo, holds.hi - 1);
}

/// The message nearest to `y` on a box from `top`, `h` high (rail.odin:60-66).
pub fn index_at(y: f32, top: f32, h: f32, n: u32) ?u32 {
    if (n == 0) return null;
    if (n == 1 or h <= 0) return 0;
    const p = std.math.clamp((y - top) / h, 0, 1);
    const nearest: u32 = @intFromFloat(p * @as(f32, @floatFromInt(n - 1)) + 0.5);
    return @min(nearest, n - 1);
}

/// A strip's width as a share of the full one: the active one full, its neighbours less (a
/// fisheye). Null: no active message (rail.odin:68-78).
pub fn scale_of(distance: ?u32) f32 {
    const d = distance orelse return 0.333;
    return switch (d) {
        0 => 1,
        1 => 0.667,
        2 => 0.417,
        else => 0.333,
    };
}

/// The first k with users[k] >= item (users.len when none).
fn lower_bound(users: []const u32, item: u32) u32 {
    var low: usize = 0;
    var high: usize = users.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (users[middle] < item) low = middle + 1 else high = middle;
    }
    return @intCast(low);
}

/// The message being read with rows first..last on screen: the first one on screen, else the
/// last one above (rail.odin:94-100).
pub fn current(users: []const u32, first: u32, last: u32) ?u32 {
    const k = lower_bound(users, first);
    if (k < users.len and users[k] <= last) return k;
    return if (k == 0) null else k - 1;
}

/// The messages whose row lies in [first, last] (rail.odin:102-105).
pub fn visible(users: []const u32, first: u32, last: u32) Range {
    return .{ .lo = lower_bound(users, first), .hi = lower_bound(users, last + 1) };
}

/// Markdown as one line of plain text: whitespace runs collapse to one space; emphasis and code
/// marks, heading, quote and list markers, fences and link targets go ("[text](url)" becomes
/// "text"). Only the first `max` bytes are read. The result is in `out` (preview.odin:9-79).
pub fn plain(md: []const u8, max: usize, out: []u8) []const u8 {
    var src = md[0..@min(md.len, max)];
    if (src.len < md.len) {
        // Not mid-character: drop a last character that the cut split.
        var k = src.len;
        while (k > 0 and src[k - 1] & 0xC0 == 0x80) k -= 1;
        if (k > 0) {
            const lead = src[k - 1];
            const size: usize = std.unicode.utf8ByteSequenceLength(lead) catch 1;
            if (k - 1 + size > src.len) src = src[0 .. k - 1];
        }
    }
    var b: Builder = .{ .out = out };
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        var l = std.mem.trim(u8, line, " \t\r\n\x0b\x0c");
        const rule = std.mem.trim(u8, l, "-*_= ").len == 0 and l.len >= 3;
        if (std.mem.startsWith(u8, l, "```") or std.mem.startsWith(u8, l, "~~~") or rule) {
            b.space = true;
            continue;
        }
        l = std.mem.trimStart(u8, l, "#> ");
        for ([_][]const u8{ "- [ ] ", "- [x] ", "- ", "* ", "+ " }) |p| {
            if (std.mem.startsWith(u8, l, p)) {
                l = l[p.len..];
                break;
            }
        }
        b.space = true;
        var i: usize = 0;
        while (i < l.len) : (i += 1) {
            const c = l[i];
            switch (c) {
                ' ', '\t' => b.space = true,
                '*', '`' => {},
                '_' => {
                    // Emphasis only at a word's edge: snake_case stays.
                    const start_edge = i == 0 or l[i - 1] == ' ' or l[i - 1] == '_';
                    const end_edge = i + 1 == l.len or l[i + 1] == ' ' or l[i + 1] == '_';
                    if (start_edge or end_edge) continue;
                    b.put("_");
                },
                '!', '[' => {
                    if (c == '!' and (i + 1 >= l.len or l[i + 1] != '[')) {
                        b.put("!");
                        continue;
                    }
                    // [text](url): keep the text, drop the url.
                    const j = if (c == '[') i + 1 else i + 2;
                    const close = std.mem.findScalar(u8, l[j..], ']') orelse {
                        b.put(l[i .. i + 1]);
                        continue;
                    };
                    b.put(l[j .. j + close]);
                    i = j + close;
                    if (i + 1 < l.len and l[i + 1] == '(') {
                        if (std.mem.findScalar(u8, l[i + 1 ..], ')')) |e| i += 1 + e;
                    }
                },
                else => b.put(l[i .. i + 1]),
            }
        }
    }
    return out[0..b.len];
}

const Builder = struct {
    out: []u8,
    len: usize = 0,
    space: bool = false,

    /// Appends `s`, after one space when a space is pending; stops at the end of `out`.
    fn put(b: *Builder, s: []const u8) void {
        if (b.space and b.len > 0 and b.len < b.out.len) {
            b.out[b.len] = ' ';
            b.len += 1;
        }
        b.space = false;
        const n = @min(s.len, b.out.len - b.len);
        @memcpy(b.out[b.len..][0..n], s[0..n]);
        b.len += n;
    }
};

// reference: src/rail/preview_test.odin:5-21
test "timeline rail: plain flattens markdown to one line" {
    const cases = [_][2][]const u8{
        .{ "# Done\n\nThe **fix** is in `src/a.odin`.", "Done The fix is in src/a.odin." },
        .{ "- one\n- [x] two\n> quoted   text", "one two quoted text" },
        .{ "See [the docs](https://x.y/z) and ![img](p.png)!", "See the docs and img!" },
        .{ "```odin\nx := 1\n```\n---\nafter", "x := 1 after" },
        .{ "keep snake_case but _drop_ this", "keep snake_case but drop this" },
        .{ "  \n\n ", "" },
    };
    var out: [PREVIEW_BYTES]u8 = undefined;
    for (cases) |c| try std.testing.expectEqualStrings(c[1], plain(c[0], PREVIEW_BYTES, &out));
    try std.testing.expectEqualStrings("aç", plain("ação", 3, &out));
    try std.testing.expectEqualStrings("a", plain("ação", 2, &out));
}

// reference: src/rail/rail_test.odin:5-19, 22-27 and 40-55
test "timeline rail: positions, fisheye, current and visible messages" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(0, frac(0, 1));
    try expectEqual(0, frac(0, 5));
    try expectEqual(0.5, frac(2, 5));
    try expectEqual(1, frac(4, 5));
    try expectEqual(1, frac(9, 5));
    try expectEqual(0, index_at(100, 100, 80, 5));
    try expectEqual(0, index_at(109, 100, 80, 5));
    try expectEqual(1, index_at(111, 100, 80, 5));
    try expectEqual(0, index_at(-50, 100, 80, 5));
    try expectEqual(4, index_at(999, 100, 80, 5));
    try expectEqual(0, index_at(5, 0, 0, 1));
    try expectEqual(null, index_at(5, 0, 10, 0));
    try expectEqual(1, scale_of(0));
    try expectEqual(0.667, scale_of(1));
    try expectEqual(0.417, scale_of(2));
    try expectEqual(0.333, scale_of(3));
    try expectEqual(0.333, scale_of(null));
    const users = [_]u32{ 2, 5, 9, 14 };
    try expectEqual(null, current(&users, 0, 1));
    try expectEqual(0, current(&users, 0, 3));
    try expectEqual(1, current(&users, 3, 12));
    try expectEqual(1, current(&users, 6, 8));
    try expectEqual(3, current(&users, 99, 120));
    try expectEqual(Range{ .lo = 1, .hi = 3 }, visible(&users, 4, 9));
    try expectEqual(0, visible(&users, 10, 13).hi - visible(&users, 10, 13).lo);
    try expectEqual(1, visible(&users, 10, 14).hi - visible(&users, 10, 14).lo);
    try expectEqual(0, visible(&.{}, 0, 4).hi - visible(&.{}, 0, 4).lo);
}

// reference: src/rail/rail_test.odin:63-91 and 112-125 (`test_buckets`, `hover`)
test "timeline rail: messages share strips when the box is short" {
    const expectEqual = std.testing.expectEqual;
    const m = strips(300, 740, MIN_GAP);
    try std.testing.expect(m < 300 and m > 1);
    try std.testing.expect(740 / @as(f32, @floatFromInt(m - 1)) >= MIN_GAP);
    try std.testing.expect(740 / @as(f32, @floatFromInt(m)) < MIN_GAP);
    try expectEqual(12, strips(12, 88, MIN_GAP));
    for (0..12) |k| try expectEqual(@as(u32, @intCast(k)), bucket_of(@intCast(k), 12, 12));
    try expectEqual(1, strips(1, 0, MIN_GAP));
    try expectEqual(1, strips(5, 0, MIN_GAP));
    try expectEqual(12, strips(12, 66, MIN_GAP));
    const cases = [_][2]u32{ .{ 300, m }, .{ 7, 3 }, .{ 10, 10 }, .{ 1000, 149 }, .{ 5, 1 } };
    for (cases) |c| {
        var next: u32 = 0;
        for (0..c[1]) |j| {
            const holds = bucket(@intCast(j), c[0], c[1]);
            try expectEqual(next, holds.lo);
            try std.testing.expect(holds.hi > holds.lo);
            for (holds.lo..holds.hi) |k| {
                try expectEqual(@as(u32, @intCast(j)), bucket_of(@intCast(k), c[0], c[1]));
            }
            next = holds.hi;
        }
        try expectEqual(c[0], next);
    }
    try expectEqual(null, hover(5, 0, 10, 0, 0));
    try expectEqual(2, hover(1, 0, 2, 5, 1));
}

test "timeline rail: the user rows follow a changed row and a page of older rows" {
    const testing = std.testing;
    const wire = ymir_client.wire;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    var timeline: Timeline = .init(testing.allocator);
    defer timeline.deinit();
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},
        \\ "history_cursor":"3","items":[
        \\ {"id":"u_1","kind":"user_message","status":"completed","data":{"text":"one"}},
        \\ {"id":"u_2","kind":"user_message","status":"completed","data":{"text":" "}},
        \\ {"id":"a_1","kind":"agent_message","status":"completed","data":{"text":"done"}}]}
    , options));
    var rail: Rail = .{};
    defer rail.deinit(testing.allocator);
    try testing.expectEqualSlices(u32, &.{0}, try rail.sync_users(testing.allocator, &timeline));
    try testing.expectEqualSlices(u32, &.{0}, try rail.sync_users(testing.allocator, &timeline));

    // The blank prompt takes a text: it is a user row now.
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena,
        \\{"seq":2,"session":"s","type":"item.completed","data":{"id":"u_2",
        \\ "kind":"user_message","status":"completed","data":{"text":"two"}}}
    , options);
    try testing.expectEqual(.applied, try timeline.apply(arena, event));
    const changed = try rail.sync_users(testing.allocator, &timeline);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, changed);

    // A page of older rows moves every row.
    const page = try std.json.parseFromSliceLeaky(wire.ItemsResult, arena,
        \\{"items":[
        \\ {"id":"u_0","kind":"user_message","status":"completed","data":{"text":"zero"}}
        \\],"next":"1"}
    , options);
    try testing.expectEqual(1, try timeline.prepend(arena, page));
    const moved = try rail.sync_users(testing.allocator, &timeline);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, moved);
}
