//! Held mail: the messages that wait for the user in the open session, with their text. To show
//! them marks nothing as read; Continue gives them to the session. Close and Escape keep them.

const HeldMail = @This();
const std = @import("std");
const titan = @import("titan");
const wire = @import("ymir_client").wire;
const clip_utf8 = titan.markdown.clip_utf8;

const Allocator = std.mem.Allocator;
const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const DialogHeader = titan.components.DialogHeader;

pub const SESSION_BYTES_MAX = @import("ymir_client").client.SESSION_ID_BYTES_MAX;
/// The text that one dialog lays out; the rest of a longer message is in the conversation
/// after Continue.
const TEXT_BYTES_MAX = 64 * 1024;
/// The card's width, in logical pixels.
const WIDTH = 640;
/// What the card keeps free of the window's height for its header, buttons and margins.
const FRAME_LINES = 11;

pub const Action = enum { none, resume_session };

const State = union(enum) {
    loading,
    failed,
    ready: wire.InboxResult,
};

open: bool = false,
state: State = .loading,
/// The memory of a `ready` result.
arena: ?std.heap.ArenaAllocator = null,
/// The messages that Continue sent on; a refused Continue shows them again.
sent: u32 = 0,
session_bytes: [SESSION_BYTES_MAX]u8 = undefined,
session_len: u8 = 0,

pub fn deinit(held: *HeldMail) void {
    held.clear();
    held.* = undefined;
}

/// Opens the dialog for `id`; `show` or `fail` ends its loading. False: the id does not fit.
pub fn start(held: *HeldMail, id: []const u8) bool {
    if (id.len == 0 or id.len > SESSION_BYTES_MAX) return false;
    held.clear();
    held.open = true;
    @memcpy(held.session_bytes[0..id.len], id);
    held.session_len = @intCast(id.len);
    return true;
}

pub fn session(held: *const HeldMail) []const u8 {
    return held.session_bytes[0..held.session_len];
}

/// Takes the messages of `id`, with the arena that holds them.
pub fn show(
    held: *HeldMail,
    id: []const u8,
    arena: std.heap.ArenaAllocator,
    result: wire.InboxResult,
) void {
    var owned = arena;
    if (!held.open or !std.mem.eql(u8, id, held.session())) return owned.deinit();
    held.clear();
    held.arena = owned;
    held.state = .{ .ready = result };
}

pub fn fail(held: *HeldMail, id: []const u8) void {
    if (held.open and std.mem.eql(u8, id, held.session())) held.state = .failed;
}

pub fn close(held: *HeldMail) void {
    held.open = false;
    held.clear();
}

fn clear(held: *HeldMail) void {
    held.state = .loading;
    if (held.arena) |arena| arena.deinit();
    held.arena = null;
}

/// `name` is the session's title.
pub fn draw(held: *HeldMail, ctx: *Context, name: []const u8) titan.context.Error!Action {
    const metrics = &ctx.metrics;
    const pixel = metrics.unit == .pixel;
    // The card keeps 24 logical pixels from each side of a narrow window.
    const width_max = metrics.size.width - if (pixel) 48 * metrics.line / 20 else 4;
    const width = @max(1, @min(if (pixel) WIDTH * metrics.line / 20 else WIDTH / 10, width_max));
    const inner_width = @max(1, width - 2 * metrics.gap(.compact_height));
    const inner: titan.element.Sizing = .{ .fixed = inner_width };
    const modal = titan.Dialog.new()
        .tag("held_mail")
        .width(width)
        .padding(.compact_height);
    const result = try modal.begin(ctx, @src(), &held.open);
    if (result.card == null) {
        if (held.arena != null) held.clear();
        return .none;
    }
    defer modal.end(ctx);
    const header = try DialogHeader.show(ctx, @src(), "Mail that waits", .{
        .width = inner,
        .close_tag = "held_mail_close",
    });
    if (header) {
        held.close();
        ctx.refresh(@src());
        return .none;
    }
    {
        const column = try elements.open(ctx).begin_and_close(ctx, DialogHeader.body(inner)
            .at(@src()));
        defer column.end(ctx);
        _ = try titan.label(ctx, @src(), name, .{ .role = .medium, .color = .strong });
        _ = try titan.label(ctx, @src(), "It came while the session was closed. " ++
            "Continue gives it to the session.", .{ .role = .small, .color = .muted });
        switch (held.state) {
            .loading => _ = try titan.label(ctx, @src(), "Loading the messages…", .{
                .role = .small,
                .color = .muted,
            }),
            .failed => _ = try titan.label(ctx, @src(), "The messages could not be read. " ++
                "They still wait.", .{ .role = .small }),
            .ready => |*mail| try draw_messages(ctx, mail, inner),
        }
    }
    const row = try elements.open(ctx).begin_and_close(ctx, div().at(@src()).w(inner)
        .justify_end().gap(.md).pt(.md));
    defer row.end(ctx);
    const closed = try titan.Button.draw(ctx, @src(), "Close", .{
        .tag = "held_mail_cancel",
        .size = .large,
    });
    const continued = try titan.Button.draw(ctx, @src(), "Continue", .{
        .tag = "held_mail_continue",
        .variant = .primary,
        .size = .large,
    });
    if (!closed and !continued) return .none;
    held.close();
    ctx.refresh(@src());
    return if (continued) .resume_session else .none;
}

/// The messages, oldest first, in a box that scrolls when they are taller than the window.
fn draw_messages(
    ctx: *Context,
    mail: *const wire.InboxResult,
    inner: titan.element.Sizing,
) titan.context.Error!void {
    const scroll_id = try ctx.make_id(@src(), .none);
    const content_id = try ctx.make_id(@src(), .none);
    const height_max = @max(
        4 * ctx.metrics.line,
        ctx.metrics.size.height - FRAME_LINES * ctx.metrics.line,
    );
    const content = if (ctx.box_of(content_id)) |box| box.height else height_max;
    if (ctx.box_of(scroll_id)) |box| {
        if (@abs(box.height - @min(content, height_max)) > 1) ctx.redo_frame(@src());
    }
    var tree = elements.open(ctx);
    defer tree.close();
    var frame = try tree.begin(ctx, div().with_id(scroll_id).tag("held_mail_list").flex_col()
        .w(inner).h(.{ .fixed = @min(content, height_max) }).overflow_y_scroll());
    defer frame.end(ctx);
    var list = try frame.begin(ctx, div().with_id(content_id).flex_col().w(.grow).min_w(0)
        .gap(.lg));
    defer list.end(ctx);
    var bytes: usize = 0;
    var shown: usize = 0;
    var cut = false;
    for (mail.items, 0..) |entry, index| {
        if (cut or bytes >= TEXT_BYTES_MAX) break;
        const text = clip_utf8(entry.text, TEXT_BYTES_MAX - bytes);
        cut = text.len < entry.text.len;
        bytes += text.len;
        shown += 1;
        const message = try ctx.make_id(@src(), .{ .number = @intCast(index) });
        try list.lower(ctx, div().with_id(message).tag("held_mail_message").flex_col()
            .w(.grow).min_w(0).gap(.xs)
            .child(elements.text(entry.from).text_role(.small).text_color(.muted))
            .child(elements.text(text).text_role(.ui).text_color(.text)));
    }
    var buffer: [96]u8 = undefined;
    const waiting: usize = @intCast(@max(mail.count, 0));
    const note: []const u8 = if (waiting == 0)
        "No message waits now."
    else if (cut)
        "The text is longer than this window shows."
    else if (waiting > shown)
        std.mem.print(&buffer, "{d} more wait.", .{waiting - shown}) catch unreachable
    else
        return;
    try list.lower(ctx, elements.text(note).text_role(.small).text_color(.muted));
}
