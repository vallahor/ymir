//! The hover card beside a sidebar worker row: its role, title, identity, status, description,
//! what it does now or its result, and what a click does. Layout and texts follow
//! src/gui/app_sidebar_card.odin (worker_card_view, side_card) at a0301b53d.
const std = @import("std");
const ymui = @import("ymui");
const app_file = @import("app.zig");
const workers = @import("worker_tabs.zig");

const Context = ymui.Context;
const ColorToken = ymui.command.ColorToken;
const Rect = ymui.metrics.Rect;
const TextRole = ymui.metrics.TextRole;
const SourceLocation = std.lang.SourceLocation;
const Piece = ymui.text_wrap.Piece;
const Error = app_file.Error;

/// In logical pixels: WTIP_W (src/gui/app_sidebar.odin:64), the padding, the margin and the
/// narrowest card (src/gui/app_sidebar_card.odin:155-159).
const WIDTH_MAX: f32 = 380;
const WIDTH_MIN: f32 = 180;
const PAD: f32 = 12;
const MARGIN: f32 = 8;
const DESCRIPTION_LINES_MAX = 3;
/// "Description: " or a heading, a text of the host's limits, and "…".
const LINE_BYTES_MAX = 512;
/// The wrapped lines of one description; the bytes of the wrapper's list.
const WRAP_BYTES_MAX = 4096;
/// "name · id".
pub const IDENTITY_BYTES_MAX = app_file.TITLE_BYTES_MAX + " · ".len +
    app_file.SESSION_ID_BYTES_MAX;

pub const View = struct {
    kind: []const u8,
    title: []const u8,
    identity: []const u8,
    metadata: []const u8,
    description: []const u8,
    heading: []const u8,
    body: []const u8,
    footer: []const u8,
    status_color: ColorToken,
    body_color: ColorToken,
};

pub const Worker = struct {
    title: []const u8,
    /// It has a display title: its name and its id show under it.
    display: bool = false,
    name: []const u8 = "",
    id: []const u8,
    description: []const u8 = "",
    state: workers.State,
};

/// The card of a worker (src/gui/app_sidebar_card.odin:20-55). The wire has no agent, role,
/// stats, plan progress, result, activity or end time: those parts are left out.
pub fn worker_view(worker: Worker, identity_buffer: *[IDENTITY_BYTES_MAX]u8) View {
    var identity: []const u8 = "";
    if (worker.display) {
        identity = worker.id;
        if (worker.name.len > 0 and !std.mem.eql(u8, worker.name, worker.id)) {
            identity = std.mem.print(identity_buffer, "{s} · {s}", .{
                worker.name,
                worker.id,
            }) catch unreachable; // Sized for the longest name and id.
        }
    }
    const failed = worker.state == .failed;
    const running = worker.state == .running;
    return .{
        .kind = "Worker",
        .title = worker.title,
        .identity = identity,
        .metadata = worker.state.caption(),
        .description = if (worker.description.len > 0)
            worker.description
        else
            "No description available.",
        .heading = if (running) "Now" else if (failed) "Why it failed" else "Result",
        .body = "No current activity.",
        .footer = "Click to open its transcript",
        .status_color = if (failed) .danger else if (running) .accent else .muted,
        .body_color = if (failed) .danger else if (running) .muted else .text,
    };
}

/// The card at the right of `row` (src/gui/app_sidebar_card.odin:152-213): none in cells, or
/// when the window has no room for it beside the row.
pub fn draw(ctx: *Context, row: Rect, view: View, gap_run: f32, gap_reply: f32) Error!void {
    if (ctx.metrics.unit != .pixel) return;
    const unit = ctx.metrics.line / 20;
    const frame = ctx.metrics.size;
    const pad = PAD * unit;
    const margin = MARGIN * unit;
    const x = row.x + row.width + margin;
    const width = @min(WIDTH_MAX * unit, frame.width - margin - x);
    // No card may cover its hovered row, even at the narrowest window.
    if (width < WIDTH_MIN * unit) return;
    const inner = width - 2 * pad;
    const small = ctx.label_size(.{ .role = .small }, "H").height;
    const medium = ctx.label_size(.{ .role = .medium }, "H").height;
    const identity_height: f32 = if (view.identity.len > 0) small else 0;
    const chrome = 2 * pad + medium + identity_height + 4 * small + 2 * gap_run + gap_reply;
    const available = frame.height - 2 * margin - chrome;
    if (available < small) return;

    var description_buffer: [LINE_BYTES_MAX]u8 = undefined;
    const description = joined(&description_buffer, "Description", view.description);
    var wrap_bytes: [WRAP_BYTES_MAX]u8 = undefined;
    var wrap_memory: std.heap.FixedBufferAllocator = .init(&wrap_bytes);
    const scratch = wrap_memory.allocator();
    var pieces: std.ArrayList(Piece) = .empty;
    const runs = [_]ymui.text_wrap.Run{.{
        .start = 0,
        .len = @intCast(description.len),
        .role = .small,
    }};
    try ymui.text_wrap.wrap(scratch, ctx.measure.?, description, &runs, inner, &pieces);
    const fit_lines: usize = @intFromFloat(@floor(available / small));
    const count = @min(pieces.items.len, DESCRIPTION_LINES_MAX, fit_lines);
    const height = chrome + @as(f32, @floatFromInt(count)) * small;
    const y = std.math.clamp(row.y, margin, @max(margin, frame.height - margin - height));

    _ = try ymui.layer_begin(ctx, @src(), .{
        .origin = .{ .x = x, .y = y },
        .card = .{
            .tag = "worker_card",
            .direction = .row,
            .width = .{ .fixed = width },
            .height = .{ .fixed = height },
            .fill = .surface,
            .border = .thin,
            .border_color = .border_focus,
            .overlay_border = true,
            .radius = .card,
        },
    });
    defer ymui.layer_end(ctx);
    try space(ctx, @src(), pad);
    _ = try ymui.column_begin(ctx, @src(), .{ .width = .{ .fixed = inner } });
    try space(ctx, @src(), pad);
    try line(ctx, @src(), view.kind, .{ .role = .small, .color = .muted, .center = true }, inner);
    try line(ctx, @src(), view.title, .{
        .role = .medium,
        .color = .strong,
        .center = true,
    }, inner);
    var fit_buffer: [LINE_BYTES_MAX]u8 = undefined;
    if (view.identity.len > 0) {
        var identity_buffer: [LINE_BYTES_MAX]u8 = undefined;
        const identity = inline_text(&identity_buffer, view.identity);
        const shown = fit(ctx, identity, inner, false, &fit_buffer);
        try line(ctx, @src(), shown, .{ .role = .small, .color = .faint_text }, inner);
    }
    try line(ctx, @src(), view.metadata, .{
        .role = .small,
        .color = view.status_color,
        .center = true,
    }, inner);
    try space(ctx, @src(), gap_run);
    for (pieces.items[0..count], 0..) |piece, i| {
        const more = i + 1 == count and count < pieces.items.len;
        const text = fit(ctx, description[piece.start..piece.end], inner, more, &fit_buffer);
        try line_keyed(ctx, @src(), text, .{ .role = .small, .color = .text }, inner, i);
    }
    try space(ctx, @src(), gap_run);
    var body_buffer: [LINE_BYTES_MAX]u8 = undefined;
    const body = fit(ctx, joined(&body_buffer, view.heading, view.body), inner, false, &fit_buffer);
    try line(ctx, @src(), body, .{ .role = .small, .color = view.body_color }, inner);
    try space(ctx, @src(), gap_reply);
    try line(ctx, @src(), view.footer, .{
        .role = .small,
        .color = .faint_text,
        .center = true,
    }, inner);
    ymui.column_end(ctx);
    try space(ctx, @src(), pad);
}

const Look = struct { role: TextRole, color: ColorToken, center: bool = false };

/// One line of the card: centered lines are cut with "…" like the others.
fn line(ctx: *Context, src: SourceLocation, text: []const u8, look: Look, width: f32) Error!void {
    try line_keyed(ctx, src, text, look, width, 0);
}

fn line_keyed(
    ctx: *Context,
    src: SourceLocation,
    text: []const u8,
    look: Look,
    width: f32,
    key: usize,
) Error!void {
    var buffer: [LINE_BYTES_MAX]u8 = undefined;
    const shown = if (look.center) fit_role(ctx, look.role, text, width, &buffer) else text;
    _ = try ymui.box_begin(ctx, src, .{
        .key = .{ .number = key },
        .width = .{ .fixed = width },
        .align_x = if (look.center) .center else .start,
        .clip_x = true,
    });
    _ = try ymui.label(ctx, @src(), shown, .{
        .role = look.role,
        .color = look.color,
        .wrap = .none,
    });
    ymui.box_end(ctx);
}

/// An empty room `size` wide in a row, or high in a column.
fn space(ctx: *Context, src: SourceLocation, size: f32) Error!void {
    if (size <= 0) return;
    _ = try ymui.box_begin(ctx, src, .{
        .width = .{ .fixed = size },
        .height = .{ .fixed = size },
    });
    ymui.box_end(ctx);
}

/// "label: text" on one line, cut at the buffer.
fn joined(buffer: *[LINE_BYTES_MAX]u8, label: []const u8, text: []const u8) []const u8 {
    const head = std.mem.print(buffer, "{s}: ", .{label}) catch return "";
    const rest = inline_text(buffer[head.len..], text);
    return buffer[0 .. head.len + rest.len];
}

/// `text` on one line: each control character and line or paragraph separator becomes a space
/// (side_card_inline, src/gui/app_sidebar_card.odin:96-114). Cut at a codepoint to `out`.
fn inline_text(out: []u8, text: []const u8) []const u8 {
    var length: usize = 0;
    const view = std.unicode.Utf8View.init(text) catch return "";
    var it = view.iterator();
    while (it.nextCodepointSlice()) |bytes| {
        const r = std.unicode.utf8Decode(bytes) catch unreachable; // A valid view.
        const blank = r < 0x20 or (r >= 0x7f and r <= 0x9f) or r == 0x2028 or r == 0x2029;
        const size = if (blank) 1 else bytes.len;
        if (length + size > out.len) break;
        if (blank) out[length] = ' ' else @memcpy(out[length..][0..bytes.len], bytes);
        length += size;
    }
    return out[0..length];
}

/// side_card_line (src/gui/app_sidebar_card.odin:116-121): the text when it fits and no line
/// follows it, else its longest start with "…" that fits.
fn fit(
    ctx: *const Context,
    text: []const u8,
    width: f32,
    more: bool,
    buffer: *[LINE_BYTES_MAX]u8,
) []const u8 {
    if (!more) return fit_role(ctx, .small, text, width, buffer);
    const ellipsis = "…";
    if (text.len + ellipsis.len <= buffer.len) {
        @memcpy(buffer[0..text.len], text);
        @memcpy(buffer[text.len..][0..ellipsis.len], ellipsis);
        const whole = buffer[0 .. text.len + ellipsis.len];
        if (ctx.text_size(.small, whole).width <= width) return whole;
    }
    return @import("sidebar.zig").fit_text(ctx, .small, text, width, buffer);
}

fn fit_role(
    ctx: *const Context,
    role: TextRole,
    text: []const u8,
    width: f32,
    buffer: *[LINE_BYTES_MAX]u8,
) []const u8 {
    return @import("sidebar.zig").fit_text(ctx, role, text, width, buffer);
}
