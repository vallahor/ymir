//! The toasts: a stack of short notices at the bottom right of the frame, over the page and
//! under the menus, the newest at the bottom. An error toast has Copy (then "Copied") and ✕,
//! and goes after `ERROR_MS`; the pointer over the stack holds it. The disk toast says the
//! free space is low; its button offers to show what takes the space, and it stays until ✕.

const std = @import("std");
const ymui = @import("ymui");

const Context = ymui.Context;
const RowView = @import("ymir_client").timeline.RowView;
const clip_utf8 = @import("markdown.zig").clip_utf8;
const assert = std.debug.assert;

pub const Error = ymui.context.Error;

/// The toasts that show at once: a new one drops the oldest.
pub const TOAST_MAX: u32 = 4;
/// An error toast goes this long after it came.
pub const ERROR_MS: u64 = 8000;
/// The pointer over the stack keeps each toast at least this long.
pub const HOLD_MS: u64 = 1500;
/// A toast that stays until ✕.
pub const FOREVER_MS: u64 = 1 << 62;
/// A longer text shows its start.
pub const TEXT_BYTES_MAX: u32 = 512;
/// Keep the full path for Copy path, even if the card clips its label.
pub const PATH_BYTES_MAX: u32 = 4096;

/// The free space under which the disk toast comes, and over which it can come again.
pub const DISK_LOW: u64 = 20 << 30;
pub const DISK_OK: u64 = 22 << 30;
/// The free space is measured again after this long.
pub const DISK_CHECK_MS: u64 = 60_000;
/// The bytes of a size text ("1023.9 GB").
const SIZE_BYTES_MAX = 32;

pub const Kind = enum(u8) {
    /// An error: Copy and ✕.
    failure,
    /// Information: only ✕.
    info,
    /// A saved file: Copy path and ✕.
    success,
    /// The disk is almost full: "See what takes it" and ✕.
    disk,
};

pub const Toast = struct {
    text_bytes: [PATH_BYTES_MAX]u8 = undefined,
    text_len: u16 = 0,
    /// Distinguish failures that differ only beyond the displayed text.
    tail_hash: ?u64 = null,
    kind: Kind,
    /// The frame clock's time at which it goes.
    until_ms: u64,
    /// Copy was clicked: the button says "Copied".
    copied: bool = false,

    pub fn text(toast: *const Toast) []const u8 {
        return toast.text_bytes[0..toast.text_len];
    }
};

/// What a click on a toast asks of the frame.
pub const Action = enum(u8) {
    none,
    /// The disk toast's "See what takes it".
    open_storage,
};

pub const Toasts = struct {
    /// The oldest first.
    list: [TOAST_MAX]Toast = undefined,
    count: u32 = 0,
    /// The disk toast came, and the free space did not rise over `DISK_OK` since.
    disk_warned: bool = false,
    /// The live GUI sets this to its frame clock before it reads a batch of host events.
    live_ms: ?u64 = null,

    pub fn items(toasts: *const Toasts) []const Toast {
        return toasts.list[0..toasts.count];
    }

    /// Adds a toast at the bottom; with `TOAST_MAX` shown, the oldest goes.
    pub fn push(toasts: *Toasts, kind: Kind, text: []const u8, until_ms: u64) void {
        if (kind == .success) assert(text.len <= PATH_BYTES_MAX);
        const shown = if (kind == .success) text else clip_utf8(text, TEXT_BYTES_MAX);
        const tail_hash = if (kind == .failure and shown.len < text.len)
            std.hash.Wyhash.hash(0, text[shown.len..])
        else
            null;
        if (kind == .failure and toasts.count > 0) {
            const last = &toasts.list[toasts.count - 1];
            if (last.kind == .failure and last.tail_hash == tail_hash and
                std.mem.eql(u8, last.text(), shown))
            {
                last.until_ms = @max(last.until_ms, until_ms);
                return;
            }
        }
        if (toasts.count == TOAST_MAX) toasts.remove(0);
        assert(toasts.count < TOAST_MAX);
        var toast: Toast = .{
            .kind = kind,
            .until_ms = until_ms,
            .text_len = @intCast(shown.len),
            .tail_hash = tail_hash,
        };
        @memcpy(toast.text_bytes[0..shown.len], shown);
        toasts.list[toasts.count] = toast;
        toasts.count += 1;
    }

    /// An error toast that goes after `ERROR_MS`.
    pub fn push_error(toasts: *Toasts, text: []const u8, now_ms: u64) void {
        toasts.push(.failure, text, now_ms +| ERROR_MS);
    }

    /// Only newly completed items of the open session reach this path, never snapshot rows.
    pub fn observe_item(toasts: *Toasts, row: *const RowView, now_ms: u64) void {
        switch (row.kind) {
            .agent_message => if (row.state == .failed) {
                const reason = if (row.extra.len == 0) "Agent message failed" else row.extra;
                toasts.push_error(reason, now_ms);
            },
            .notice => if (row.body.len > 0) {
                switch (row.detail.notice) {
                    .info, .warning => toasts.push(.info, row.body, now_ms +| ERROR_MS),
                    .@"error" => toasts.push_error(row.body, now_ms),
                }
            },
            else => {},
        }
    }

    pub fn remove(toasts: *Toasts, index: u32) void {
        assert(index < toasts.count);
        const rest = toasts.list[index + 1 .. toasts.count];
        @memmove(toasts.list[index .. toasts.count - 1], rest);
        toasts.count -= 1;
    }

    /// The disk's free space, measured: under `DISK_LOW` the disk toast comes once; it can come
    /// again only after the free space rose over `DISK_OK`.
    pub fn observe_disk(toasts: *Toasts, free_bytes: u64) void {
        if (free_bytes > DISK_OK) toasts.disk_warned = false;
        if (free_bytes >= DISK_LOW or toasts.disk_warned) return;
        toasts.disk_warned = true;
        var size_buffer: [SIZE_BYTES_MAX]u8 = undefined;
        var text_buffer: [SIZE_BYTES_MAX + 32]u8 = undefined;
        const size = size_text(&size_buffer, free_bytes);
        const text = std.mem.print(&text_buffer, "Only {s} left on the disk", .{size}) catch
            unreachable;
        toasts.push(.disk, text, FOREVER_MS);
    }
};

/// A size in bytes for a person: "1.5 GB" from a GiB on, "12.0 MB" from a MiB on, else KB
/// rounded up.
pub fn size_text(buffer: *[SIZE_BYTES_MAX]u8, bytes: u64) []const u8 {
    const gib: u64 = 1 << 30;
    const mib: u64 = 1 << 20;
    if (bytes >= gib) return print_tenths(buffer, bytes, gib, "GB");
    if (bytes >= mib) return print_tenths(buffer, bytes, mib, "MB");
    return std.mem.print(buffer, "{d} KB", .{@divFloor(bytes + 1023, 1024)}) catch unreachable;
}

fn print_tenths(buffer: *[SIZE_BYTES_MAX]u8, bytes: u64, unit: u64, name: []const u8) []const u8 {
    const value = @as(f64, @floatFromInt(bytes)) / @as(f64, @floatFromInt(unit));
    const tenths: u64 = @intFromFloat(@round(value * 10));
    return std.mem.print(buffer, "{d}.{d} {s}", .{ tenths / 10, tenths % 10, name }) catch
        unreachable;
}

const ERROR_LINES_MAX = 12;

const ErrorMessage = struct {
    lines: [ERROR_LINES_MAX][]const u8 = undefined,
    count: u8 = 0,
    width: f32,

    fn add(message: *ErrorMessage, bytes: []const u8, limit: u8) bool {
        if (message.count == limit) {
            message.lines[limit - 1] = "…";
            return false;
        }
        message.lines[message.count] = bytes;
        message.count += 1;
        return true;
    }

    fn wrap(message: *ErrorMessage, ctx: *const Context, bytes: []const u8, limit: u8) void {
        assert(bytes.len <= TEXT_BYTES_MAX);
        assert(limit > 0);
        assert(limit <= ERROR_LINES_MAX);
        // A piece consumes at least one byte, except for a possible empty first piece.
        var storage: [TEXT_BYTES_MAX + 1]ymui.text_wrap.Piece = undefined;
        var pieces: std.ArrayList(ymui.text_wrap.Piece) = .initBuffer(&storage);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            pieces.clearRetainingCapacity();
            ymui.text_wrap.wrap_plain(.failing, ctx.measure.?, line, message.width, &pieces) catch
                unreachable; // All pieces fit in storage.
            for (pieces.items) |piece| {
                if (!message.add(line[piece.start..piece.end], limit)) return;
            }
        }
    }

    fn draw(message: *const ErrorMessage, ctx: *Context) Error!void {
        _ = try ymui.box_begin(ctx, @src(), .{
            .direction = .column,
            .width = .{ .fixed = message.width },
            .clip_x = true,
        });
        defer ymui.box_end(ctx);
        for (message.lines[0..message.count], 0..) |line, index| {
            // The line must keep its slot even if the message contains an empty paragraph.
            _ = try ymui.label(ctx, @src(), if (line.len == 0) " " else line, .{
                .key = .{ .number = index },
                .wrap = .none,
                .text_width = .advance,
            });
        }
    }
};

fn error_card(
    ctx: *Context,
    card: *ymui.element.BoxOptions,
    bytes: []const u8,
    button: []const u8,
    count: u32,
) ErrorMessage {
    const metrics = ctx.metrics;
    const measure = ctx.measure.?;
    const label = measure.label(.{ .role = .ui }, button);
    const controls = metrics.text_width(label.width) + metrics.line;
    const sides = 2 * (metrics.gap(.lg) + metrics.gap(.lg));
    const padding = 2 * metrics.gap(.md);
    const count_float: f32 = @floatFromInt(count);
    const room = metrics.size.height - 2 * metrics.gap(.xl) - (count_float - 1) * metrics.gap(.md);
    const rows = @floor((room / count_float - padding) / label.height);
    const limit: u8 = @intFromFloat(std.math.clamp(rows, 1, ERROR_LINES_MAX));
    var message: ErrorMessage = .{ .width = @max(0, card.width.fixed - sides - controls) };
    message.wrap(ctx, bytes, limit);
    const line_count: f32 = @floatFromInt(message.count);
    card.height.fixed = @max(card.height.fixed, label.height * line_count + padding);
    return message;
}

/// The pointer over the stack holds its toasts, even on the frame when their time runs out.
pub fn draw(toasts: *Toasts, ctx: *Context) Error!Action {
    const now = ctx.now_ms;
    if (toasts.count == 0) return .none;
    const pixel = ctx.metrics.unit == .pixel;
    // The stack's padding is its space from the frame's edges.
    const stack_id = try ymui.layer_begin(ctx, @src(), .{
        .layer = .toast,
        .occlusion = .except_scroll,
        .placement = .bottom_right,
        .card = .{
            .tag = "toasts",
            .direction = .column,
            .padding = if (pixel) .xl else .sm,
            .gap = .md,
        },
    });
    // The stack's box of the last layout: the pointer over it holds the toasts.
    const held = if (ctx.box_of(stack_id)) |box|
        ctx.hovered(.{ .id = stack_id, .box = box, .layer = .toast })
    else
        false;
    var index = toasts.count;
    while (index > 0) {
        index -= 1;
        const toast = &toasts.list[index];
        if (held) toast.until_ms = @max(toast.until_ms, now + HOLD_MS);
        if (now >= toast.until_ms) toasts.remove(index);
    }
    if (toasts.count == 0) ctx.refresh(@src());
    var action: Action = .none;
    var removed: ?u32 = null;
    for (toasts.list[0..toasts.count], 0..) |*toast, index_usize| {
        const at: u32 = @intCast(index_usize);
        if (toast.until_ms < FOREVER_MS) ctx.wake_at(toast.until_ms, @src());
        const border: ymui.command.ColorToken = switch (toast.kind) {
            .failure => .danger,
            .success => .success,
            .info, .disk => .border_focus,
        };
        const key: ymui.id.Key = .{ .number = at };
        var card: ymui.element.BoxOptions = if (pixel)
            ymui.toast_card.pixels(ctx, key, border)
        else
            .{
                .key = key,
                .tag = "toast",
                .width = .{ .fixed = 40 },
                .padding = .sm,
                .gap = .lg,
                .fill = .surface,
                .border = .thin,
                .border_color = border,
                .radius = .round,
                .align_y = .center,
            };
        const button_text: ?[]const u8 = switch (toast.kind) {
            .failure => if (toast.copied) "Copied" else "Copy",
            .success => if (toast.copied) "Copied" else "Copy path",
            .disk => "See what takes it",
            .info => null,
        };
        const message = if (pixel and toast.kind == .failure)
            error_card(ctx, &card, toast.text(), button_text.?, toasts.count)
        else
            null;
        const card_id = try ymui.box_begin(ctx, @src(), card);
        if (message) |*wrapped| {
            try wrapped.draw(ctx);
        } else {
            try ymui.toast_card.message(ctx, @src(), toast.text());
        }
        if (button_text) |label| {
            if (try ymui.toast_card.button(ctx, @src(), .{ .action = label }, "toast_button")) {
                switch (toast.kind) {
                    .failure, .success => {
                        try ctx.copy(toast.text());
                        toast.copied = true;
                    },
                    .disk => action = .open_storage,
                    .info => unreachable, // There is no button.
                }
            }
        }
        // The close takes the reference's "Dismiss" tooltip on its own id: a box around it
        // would change the layout of the card.
        const close_src = @src();
        if (try ymui.toast_card.button(ctx, close_src, .close, "toast_x")) {
            removed = at;
        }
        try ymui.tooltip(ctx, ymui.id.make(card_id, close_src, .none), "Dismiss", .above);
        ymui.box_end(ctx);
    }
    ymui.layer_end(ctx);
    if (removed) |at| {
        toasts.remove(at);
        ctx.refresh(@src());
    }
    return action;
}

test "toasts: a success action copies the full path" {
    const Screen = struct {
        toasts: Toasts = .{},

        pub fn run(screen: *@This(), ctx: *Context) Error!void {
            _ = try draw(&screen.toasts, ctx);
        }
    };
    const gpa = std.testing.allocator;
    var screen: Screen = .{};
    const component: [TEXT_BYTES_MAX]u8 = @splat('x');
    const path = "/p/" ++ component ++ "/s-1.png";
    screen.toasts.push(.success, path, ERROR_MS);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var testing: ymui.testing.Testing = .init(gpa, .cells(80, 24));
    defer testing.deinit();
    _ = try testing.settle(ctx, &screen);
    try std.testing.expect(std.mem.find(u8, testing.recorded(), "Copy path") != null);
    try testing.click_tag(ctx, "toast_button");
    const frame = try ymui.renderer.run_frame(ctx, &testing, &screen);
    try std.testing.expectEqualStrings(path, frame.bytes(frame.extras.clipboard.?));
    try std.testing.expect(screen.toasts.items()[0].copied);
}

test "toasts: a fifth drops the oldest, and the newest is last" {
    var toasts: Toasts = .{};
    for (0..TOAST_MAX + 1) |index| {
        var buffer: [8]u8 = undefined;
        toasts.push_error(std.mem.print(&buffer, "e{d}", .{index}) catch unreachable, 0);
    }
    try std.testing.expectEqual(TOAST_MAX, toasts.count);
    try std.testing.expectEqualStrings("e1", toasts.items()[0].text());
    try std.testing.expectEqualStrings("e4", toasts.items()[TOAST_MAX - 1].text());
    try std.testing.expectEqual(ERROR_MS, toasts.items()[0].until_ms);
}

test "toasts: repeats match the kind and the bytes beyond the visible prefix" {
    var toasts: Toasts = .{};
    const prefix: [TEXT_BYTES_MAX - 1]u8 = @splat('x');
    toasts.push(.info, &prefix ++ "α", 100);
    toasts.push_error(&prefix ++ "α", 0);
    try std.testing.expectEqual(2, toasts.count);
    try std.testing.expectEqualStrings(&prefix, toasts.items()[1].text());
    toasts.push_error(&prefix ++ "α", 1);
    try std.testing.expectEqual(2, toasts.count);
    try std.testing.expectEqual(ERROR_MS + 1, toasts.items()[1].until_ms);
    toasts.push_error(&prefix ++ "β", 2);
    try std.testing.expectEqual(3, toasts.count);
}

test "toasts: the disk toast warns once, and again only after the space rose over DISK_OK" {
    var toasts: Toasts = .{};
    toasts.observe_disk(DISK_LOW);
    try std.testing.expectEqual(0, toasts.count);
    toasts.observe_disk(DISK_LOW - 1);
    try std.testing.expectEqual(1, toasts.count);
    try std.testing.expectEqualStrings("Only 20.0 GB left on the disk", toasts.items()[0].text());
    try std.testing.expectEqual(FOREVER_MS, toasts.items()[0].until_ms);
    toasts.observe_disk(1 << 30);
    try std.testing.expectEqual(1, toasts.count);
    // Between the two limits it stays warned.
    toasts.observe_disk(21 << 30);
    toasts.observe_disk(1 << 30);
    try std.testing.expectEqual(1, toasts.count);
    toasts.observe_disk(DISK_OK + 1);
    toasts.observe_disk(1 << 30);
    try std.testing.expectEqual(2, toasts.count);
}

test "toasts: size texts" {
    var buffer: [SIZE_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("1.5 GB", size_text(&buffer, 3 << 29));
    try std.testing.expectEqualStrings("12.0 MB", size_text(&buffer, 12 << 20));
    try std.testing.expectEqualStrings("1 KB", size_text(&buffer, 1));
    try std.testing.expectEqualStrings("0 KB", size_text(&buffer, 0));
}
