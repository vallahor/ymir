//! The composer: the prompt box at the bottom of the app. Enter sends its text (`turn/start`,
//! through `link.perform`); Shift+Enter or Alt+Enter types a new line; a paste goes in as one
//! edit; Up on the first line and Down on the last line step through the texts sent before. A
//! send the server refuses keeps the text, and the reason shows above the box.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const markdown = @import("markdown.zig");

const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const TextBuffer = ymui.text_input.TextBuffer;
const RemoteError = ymir_client.client.RemoteError;
const assert = std.debug.assert;

/// The bytes of the text in the box; a longer paste keeps its start.
pub const TEXT_BYTES_MAX: u32 = 64 * 1024;
/// The texts the history keeps, and their bytes; the oldest go first.
pub const HISTORY_MAX: u32 = 100;
pub const HISTORY_BYTES_MAX: u32 = 256 * 1024;
/// The most lines the box shows; a longer text scrolls in the box.
pub const LINES_MAX: u16 = 8;
pub const NOTICE_BYTES_MAX: u32 = 256;

pub const NoticeLevel = enum(u8) { info, failure };

/// A text that starts with `!` is a shell line (`command/exec`), not a prompt.
pub const ShellLine = enum(u8) {
    /// `!cmd`: the policy check and the sandbox of the agent's bash.
    sandboxed,
    /// `!!cmd`: no policy check and no sandbox (`x-ymir/bypass`).
    bypass,
};

/// A text of the history in `history_bytes`.
pub const Span = struct {
    start: u32,
    len: u32,
};

pub const DrawOptions = struct {
    /// The composer takes the keys.
    focused: bool,
    /// The frame lines the composer may take.
    lines_max: u16,
};

pub const DrawResult = struct {
    /// Enter: send the text.
    submitted: bool = false,
    /// The box holds the focus (a press may give it).
    focused: bool = false,
};

pub const Composer = struct {
    bytes: [TEXT_BYTES_MAX]u8 = undefined,
    len: u32 = 0,
    /// Where the caret goes in the next frame, after a change from outside the box.
    caret_to: ?u32 = null,
    /// The texts sent, oldest first.
    history: std.ArrayList(Span) = .empty,
    history_bytes: std.ArrayList(u8) = .empty,
    /// The history entry in the box; null: the user's own text.
    history_cursor: ?u32 = null,
    /// The user's own text while the box shows a history entry.
    draft: std.ArrayList(u8) = .empty,
    notice_bytes: [NOTICE_BYTES_MAX]u8 = undefined,
    notice_len: u32 = 0,
    notice_level: NoticeLevel = .info,
    /// The frame lines of the last frame's layout: a change moves the box, and the next frame
    /// places the caret in the new box.
    lines_drawn: u16 = 0,

    pub fn deinit(composer: *Composer, gpa: Allocator) void {
        composer.history.deinit(gpa);
        composer.history_bytes.deinit(gpa);
        composer.draft.deinit(gpa);
        composer.* = undefined;
    }

    pub fn text(composer: *const Composer) []const u8 {
        return composer.bytes[0..composer.len];
    }

    /// Puts `value` in the box with the caret at its end; a longer text keeps its start.
    pub fn set_text(composer: *Composer, value: []const u8) void {
        const kept = markdown.clip_utf8(value, TEXT_BYTES_MAX);
        @memcpy(composer.bytes[0..kept.len], kept);
        composer.len = @intCast(kept.len);
        composer.caret_to = composer.len;
    }

    /// Replaces the last `drop` bytes of the text with `value`; a longer text keeps what fits.
    pub fn replace_end(composer: *Composer, drop: u32, value: []const u8) void {
        assert(drop <= composer.len);
        const start = composer.len - drop;
        const kept = markdown.clip_utf8(value, TEXT_BYTES_MAX - start);
        @memcpy(composer.bytes[start..][0..kept.len], kept);
        composer.len = start + @as(u32, @intCast(kept.len));
        composer.caret_to = composer.len;
    }

    /// The kind of shell line the text is, or null for a prompt.
    pub fn shell(composer: *const Composer) ?ShellLine {
        const typed = composer.text();
        if (std.mem.startsWith(u8, typed, "!!")) return .bypass;
        if (std.mem.startsWith(u8, typed, "!")) return .sandboxed;
        return null;
    }

    /// The command of a shell line: the text after its `!` or `!!`.
    pub fn shell_command(composer: *const Composer) []const u8 {
        const kind = composer.shell() orelse return "";
        const skip: usize = switch (kind) {
            .sandboxed => 1,
            .bypass => 2,
        };
        return std.mem.trim(u8, composer.text()[skip..], " \t\r\n");
    }

    pub fn history_count(composer: *const Composer) u32 {
        return @intCast(composer.history.items.len);
    }

    pub fn history_text(composer: *const Composer, index: u32) []const u8 {
        const span = composer.history.items[index];
        return composer.history_bytes.items[span.start..][0..span.len];
    }

    pub fn notice(composer: *const Composer) []const u8 {
        return composer.notice_bytes[0..composer.notice_len];
    }

    pub fn set_notice(
        composer: *Composer,
        level: NoticeLevel,
        comptime format: []const u8,
        args: anytype,
    ) void {
        var w: std.Io.Writer = .fixed(&composer.notice_bytes);
        // A longer notice keeps what fits.
        w.print(format, args) catch |err| switch (err) {
            error.WriteFailed => {},
        };
        composer.notice_len = @intCast(markdown.clip_utf8(w.buffered(), NOTICE_BYTES_MAX).len);
        composer.notice_level = level;
    }

    pub fn clear_notice(composer: *Composer) void {
        composer.notice_len = 0;
    }

    /// The server took the text: it goes into the history and the box empties.
    pub fn sent(composer: *Composer, gpa: Allocator, queued: bool) Allocator.Error!void {
        try composer.push_history(gpa, composer.text());
        composer.set_text("");
        composer.history_cursor = null;
        composer.draft.clearRetainingCapacity();
        if (queued) {
            composer.set_notice(.info, "queued: the running turn takes it", .{});
        } else {
            composer.clear_notice();
        }
    }

    /// The server refused the text: it stays in the box, with the reason.
    pub fn refused(composer: *Composer, remote: *const RemoteError) void {
        if (remote.kind) |kind| {
            composer.set_notice(.failure, "{t}: {s}", .{ kind, remote.message() });
        } else {
            composer.set_notice(.failure, "{s}", .{remote.message()});
        }
    }

    /// Adds `value` at the end of the history; an empty text and a repeat of the last one do
    /// not go in. At a limit the oldest texts go.
    pub fn push_history(
        composer: *Composer,
        gpa: Allocator,
        value: []const u8,
    ) Allocator.Error!void {
        assert(value.len <= TEXT_BYTES_MAX);
        if (value.len == 0) return;
        const count = composer.history_count();
        if (count > 0 and std.mem.eql(u8, composer.history_text(count - 1), value)) return;
        try composer.history.ensureUnusedCapacity(gpa, 1);
        try composer.history_bytes.ensureUnusedCapacity(gpa, value.len);
        // Each pass drops one entry: at most all of them.
        for (0..HISTORY_MAX + 1) |_| {
            const full_count = composer.history.items.len >= HISTORY_MAX;
            const full_bytes = composer.history_bytes.items.len + value.len > HISTORY_BYTES_MAX;
            if (!full_count and !full_bytes) break;
            composer.drop_oldest();
        }
        const start: u32 = @intCast(composer.history_bytes.items.len);
        composer.history_bytes.appendSliceAssumeCapacity(value);
        composer.history.appendAssumeCapacity(.{ .start = start, .len = @intCast(value.len) });
    }

    fn drop_oldest(composer: *Composer) void {
        assert(composer.history.items.len > 0);
        const oldest = composer.history.orderedRemove(0);
        const rest = composer.history_bytes.items[oldest.len..];
        @memmove(composer.history_bytes.items[0..rest.len], rest);
        composer.history_bytes.shrinkRetainingCapacity(rest.len);
        for (composer.history.items) |*span| span.start -= oldest.len;
    }

    /// Up: the text sent before the one in the box; the user's own text waits in `draft`.
    pub fn history_up(composer: *Composer, gpa: Allocator) Allocator.Error!void {
        const count = composer.history_count();
        if (count == 0) return;
        if (composer.history_cursor) |cursor| {
            if (cursor == 0) return;
            composer.history_cursor = cursor - 1;
        } else {
            composer.draft.clearRetainingCapacity();
            try composer.draft.appendSlice(gpa, composer.text());
            composer.history_cursor = count - 1;
        }
        composer.set_text(composer.history_text(composer.history_cursor.?));
    }

    /// Down: the text sent after the one in the box, and after the newest the user's own text.
    pub fn history_down(composer: *Composer) void {
        const cursor = composer.history_cursor orelse return;
        if (cursor + 1 < composer.history_count()) {
            composer.history_cursor = cursor + 1;
            composer.set_text(composer.history_text(cursor + 1));
        } else {
            composer.history_cursor = null;
            composer.set_text(composer.draft.items);
        }
    }

    /// The lines of text the box shows: one per line of the text, at most LINES_MAX.
    fn text_lines(composer: *const Composer) u16 {
        const breaks = std.mem.count(u8, composer.text(), "\n");
        return @intCast(@min(breaks + 1, LINES_MAX));
    }

    /// The frame lines of the composer: the notice line and the box with its border.
    pub fn frame_lines(composer: *const Composer, ctx: *const Context) u16 {
        const frame_metrics = &ctx.metrics;
        const line_height = ctx.text_size(.ui, " ").height;
        const padding: f32 = @floatFromInt(ymui.element.box_padding(frame_metrics, .xs, .thin));
        const box = line_height * @as(f32, @floatFromInt(composer.text_lines())) + 2 * padding;
        const tagged = composer.notice_len > 0 or composer.shell() != null;
        const notice_height: f32 = if (tagged) frame_metrics.line else 0;
        return @intFromFloat(@ceil((box + notice_height) / frame_metrics.line));
    }

    /// The notice line and the box. Up and Down that the box leaves step the history.
    pub fn draw(
        composer: *Composer,
        gpa: Allocator,
        ctx: *Context,
        options: DrawOptions,
    ) (ymui.context.Error || Allocator.Error)!DrawResult {
        const frame_metrics = &ctx.metrics;
        const lines = @min(composer.frame_lines(ctx), options.lines_max);
        if (lines != composer.lines_drawn) ctx.refresh(@src());
        composer.lines_drawn = lines;
        _ = try ymui.column_begin(ctx, @src(), .{
            .tag = "composer",
            .width = .grow,
            .height = .{ .fixed = @as(f32, @floatFromInt(lines)) * frame_metrics.line },
            .align_y = .end,
        });
        if (composer.notice_len > 0) {
            _ = try ymui.row_begin(ctx, @src(), .{
                .width = .grow,
                .height = .{ .fixed = frame_metrics.line },
                .clip_x = true,
            });
            _ = try ymui.label(ctx, @src(), composer.notice(), .{
                .tag = "notice",
                .color = switch (composer.notice_level) {
                    .info => .muted,
                    .failure => .danger,
                },
                .wrap = .none,
            });
            ymui.row_end(ctx);
        } else if (composer.shell()) |kind| {
            // The tag says what Enter does before the line goes.
            _ = try ymui.row_begin(ctx, @src(), .{
                .width = .grow,
                .height = .{ .fixed = frame_metrics.line },
                .clip_x = true,
            });
            _ = try ymui.label(ctx, @src(), switch (kind) {
                .sandboxed => "! shell line: the policy check and the sandbox",
                .bypass => "!! shell line: no policy check, no sandbox",
            }, .{
                .tag = "shell_tag",
                .color = switch (kind) {
                    .sandboxed => .accent,
                    .bypass => .danger,
                },
                .wrap = .none,
            });
            ymui.row_end(ctx);
        }
        var buffer: TextBuffer = .{
            .bytes = &composer.bytes,
            .len = composer.len,
            .caret_to = composer.caret_to,
        };
        const input = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
            .tag = "prompt",
            .multiline = true,
            .enter = .submit,
            .history_keys = true,
            .focus = options.focused,
            .lines = composer.text_lines(),
            .placeholder = "Prompt",
        });
        composer.len = buffer.len;
        composer.caret_to = buffer.caret_to;
        ymui.column_end(ctx);
        // The frame placed the box for the text before the keys: the next frame fits the new
        // text.
        if (composer.frame_lines(ctx) != composer.lines_drawn) ctx.refresh(@src());
        if (input.changed and composer.notice_level == .info) composer.clear_notice();
        if (input.focused) try composer.history_keys(gpa, ctx);
        return .{ .submitted = input.submitted, .focused = input.focused };
    }

    /// The Up and Down keys the box left: the history.
    fn history_keys(composer: *Composer, gpa: Allocator, ctx: *Context) Allocator.Error!void {
        for (ctx.frame_events()) |*event| {
            if (event.handled) continue;
            const key = switch (event.data) {
                .key => |key| key,
                else => continue,
            };
            if (!key.mods.is_none()) continue;
            switch (key.code) {
                .up => try composer.history_up(gpa),
                .down => composer.history_down(),
                else => continue,
            }
            ctx.handle(event, @src());
            // The box shows the new text in the next frame.
            ctx.refresh(@src());
        }
    }
};

const testing = std.testing;

test "composer: the history keeps sent texts, skips a repeat, drops the oldest at a limit" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    try composer.push_history(gpa, "");
    try testing.expectEqual(0, composer.history_count());
    for (0..HISTORY_MAX + 2) |index| {
        var buffer: [16]u8 = undefined;
        try composer.push_history(gpa, try std.mem.print(&buffer, "t{d}", .{index}));
        try composer.push_history(gpa, try std.mem.print(&buffer, "t{d}", .{index}));
    }
    try testing.expectEqual(HISTORY_MAX, composer.history_count());
    try testing.expectEqualStrings("t2", composer.history_text(0));
    try testing.expectEqualStrings("t101", composer.history_text(HISTORY_MAX - 1));

    // The byte limit drops the oldest texts too.
    const long: [TEXT_BYTES_MAX]u8 = @splat('x');
    for (0..HISTORY_BYTES_MAX / TEXT_BYTES_MAX) |index| {
        try composer.push_history(gpa, long[0 .. TEXT_BYTES_MAX - index]);
    }
    try testing.expect(composer.history_bytes.items.len <= HISTORY_BYTES_MAX);
    const newest = composer.history_text(composer.history_count() - 1);
    try testing.expectEqual(TEXT_BYTES_MAX - 3, newest.len);
}

test "composer: Up and Down step the history and give back the draft" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    composer.history_down();
    try composer.history_up(gpa);
    try testing.expectEqual(null, composer.history_cursor);
    try composer.push_history(gpa, "first");
    try composer.push_history(gpa, "second\nline");
    composer.set_text("draft");
    try composer.history_up(gpa);
    try testing.expectEqualStrings("second\nline", composer.text());
    try testing.expectEqual(@as(?u32, 11), composer.caret_to);
    try composer.history_up(gpa);
    try composer.history_up(gpa);
    try testing.expectEqualStrings("first", composer.text());
    composer.history_down();
    composer.history_down();
    try testing.expectEqualStrings("draft", composer.text());
    try testing.expectEqual(null, composer.history_cursor);
}

test "composer: a sent text joins the history; a refused one stays with its reason" {
    const gpa = testing.allocator;
    var composer: Composer = .{};
    defer composer.deinit(gpa);
    composer.set_text("hello");
    var remote: RemoteError = .{ .kind = .conflict };
    const message = "a command runs";
    @memcpy(remote.message_buffer[0..message.len], message);
    remote.message_len = message.len;
    composer.refused(&remote);
    try testing.expectEqualStrings("hello", composer.text());
    try testing.expectEqualStrings("conflict: a command runs", composer.notice());
    try testing.expectEqual(NoticeLevel.failure, composer.notice_level);
    try composer.sent(gpa, true);
    try testing.expectEqualStrings("", composer.text());
    try testing.expectEqualStrings("hello", composer.history_text(0));
    try testing.expectEqual(NoticeLevel.info, composer.notice_level);
    try composer.sent(gpa, false);
    try testing.expectEqual(0, composer.notice_len);
    // A long notice keeps what fits.
    const long: [NOTICE_BYTES_MAX + 10]u8 = @splat('y');
    composer.set_notice(.failure, "{s}", .{&long});
    try testing.expectEqual(NOTICE_BYTES_MAX, composer.notice_len);
}
