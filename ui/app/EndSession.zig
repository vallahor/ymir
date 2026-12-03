//! End session: a session that is busy asks first, in a dialog that says why it is busy. Its
//! running turn stops, its open questions are cancelled and its agent ends; its history stays.
//! Cancel is the default (Enter, unless Tab put the focus on a button); Tab stays in the card;
//! Escape and ✕ close it.

const EndSession = @This();
const std = @import("std");
const ymui = @import("ymui");
const clip_utf8 = @import("markdown.zig").clip_utf8;

const Context = ymui.Context;
const assert = std.debug.assert;

/// A host session id fits.
pub const SESSION_BYTES_MAX = 128;
/// A longer reason shows its start.
pub const WHY_BYTES_MAX = 256;
/// The card's width, in logical pixels.
const WIDTH = 440;
/// Wait bound for a writer lock after a runner was ended with force (host kills after 5 s).
pub const END_LOCK_WAIT_MS: u64 = 8_000;
pub const END_LOCK_POLL_MS: u64 = 20;
pub const END_LOCK_TRIES_MAX: u32 = END_LOCK_WAIT_MS / END_LOCK_POLL_MS;

pub const HELD_OUTSIDE_WHY = "an agent outside the session host holds it: " ++
    "close the Ymir window that runs it";
pub const STILL_OPEN_WHY = "the session did not close in this window";
pub const HELD_OUTSIDE_TEXT = "This session is in use (" ++ HELD_OUTSIDE_WHY ++
    "): stop its agent or close it, then try again";
pub const STILL_OPEN_TEXT = "This session is in use (" ++ STILL_OPEN_WHY ++
    "): stop its agent or close it, then try again";

pub const LockStep = enum(u8) { acquired, retry, held_outside };
pub const LockOutcome = enum(u8) { acquired, ask_busy, held_outside, host_error };

open: bool = false,
/// Move to Trash once it ended.
trash: bool = false,
session_bytes: [SESSION_BYTES_MAX]u8 = undefined,
session_len: u8 = 0,
why_bytes: [WHY_BYTES_MAX]u8 = undefined,
why_len: u16 = 0,
/// End session was chosen: the frame reads it once with `take`.
taken: ?Taken = null,

/// Why a session open in this window is busy.
pub const Why = enum { answer, turn, open };

pub const Busy = struct {
    /// It has an open question.
    waiting: bool,
    /// A turn runs.
    running: bool,
};

/// The session to end, with its Trash choice.
pub const Taken = struct {
    session_bytes: [SESSION_BYTES_MAX]u8,
    session_len: u8,
    trash: bool,

    pub fn session(taken: *const Taken) []const u8 {
        return taken.session_bytes[0..taken.session_len];
    }
};

/// A question waits first, then a running turn; else it is only open.
pub fn why_open(busy: Busy) Why {
    if (busy.waiting) return .answer;
    if (busy.running) return .turn;
    return .open;
}

pub fn why_text(why: Why) []const u8 {
    return switch (why) {
        .answer => "it waits for an answer",
        .turn => "a turn runs",
        .open => "it is open in this window",
    };
}

/// Formats the standard trash/end refusal toast text.
pub fn format_in_use(buffer: []u8, reason: []const u8) []const u8 {
    if (reason.len == 0) {
        return std.mem.print(
            buffer,
            "This session is in use: stop its agent or close it, then try again",
            .{},
        ) catch buffer[0..0];
    }
    return std.mem.print(
        buffer,
        "This session is in use ({s}): stop its agent or close it, then try again",
        .{reason},
    ) catch buffer[0..0];
}

/// Bounded writer-lock retry step (`app_end_session.odin:159`): waits only when a holder was
/// ended; otherwise reports held-outside at once.
pub fn end_lock_step(acquired: bool, ended: bool, tries: *u32) LockStep {
    if (acquired) return .acquired;
    if (!ended or tries.* >= END_LOCK_TRIES_MAX) return .held_outside;
    tries.* += 1;
    return .retry;
}

/// Decision step for writer-lock acquisition (`app_end_session.odin:139`): asks when busy on
/// the host without force, waits only when a runner or local view ended, else held-outside.
pub fn end_lock_decide(
    immediate_lock: bool,
    host_why: []const u8,
    host_ended: bool,
    closed_here: bool,
    force: bool,
    wait_acquired: bool,
) LockOutcome {
    if (immediate_lock) return .acquired;
    if (host_why.len > 0) return if (force) .host_error else .ask_busy;
    if ((host_ended or closed_here) and wait_acquired) return .acquired;
    return .held_outside;
}

/// Asks before the end of `session`; `why` says why it is busy (a `why_text`, or the host's).
/// False: the id does not fit, and nothing asks.
pub fn ask(end: *EndSession, session: []const u8, why: []const u8, trash: bool) bool {
    if (session.len == 0 or session.len > SESSION_BYTES_MAX) return false;
    const why_shown = clip_utf8(why, WHY_BYTES_MAX);
    end.* = .{ .open = true, .trash = trash };
    @memcpy(end.session_bytes[0..session.len], session);
    end.session_len = @intCast(session.len);
    @memcpy(end.why_bytes[0..why_shown.len], why_shown);
    end.why_len = @intCast(why_shown.len);
    return true;
}

/// The session that End session chose, once.
pub fn take(end: *EndSession) ?Taken {
    const taken = end.taken;
    end.taken = null;
    return taken;
}

pub fn draw(end: *EndSession, ctx: *Context) ymui.context.Error!void {
    const metrics = &ctx.metrics;
    const pixel = metrics.unit == .pixel;
    // The card keeps 24 logical pixels from each side of a narrow window.
    const width_max = metrics.size.width - if (pixel) 48 * metrics.line / 20 else 4;
    const width = @max(1, @min(if (pixel) WIDTH * metrics.line / 20 else WIDTH / 10, width_max));
    // Wrapped text needs a fixed width: the card's, inside its padding.
    const inner: ymui.element.Sizing = .{
        .fixed = @max(1, width - 2 * metrics.gap(.compact_height)),
    };
    const modal = ymui.Dialog.new()
        .tag("end_session")
        .close_on_outside_press(false)
        .width(width)
        // 18 logical pixels: the inset of the reference's confirmation card.
        .padding(.compact_height);
    const result = try modal.begin(ctx, @src(), &end.open);
    const card = result.card orelse return;
    defer modal.end(ctx);
    const title = if (end.trash) "Move this session to the Trash?" else "End this session?";
    {
        _ = try ymui.row_begin(ctx, @src(), .{ .width = inner, .align_y = .center, .gap = .md });
        defer ymui.row_end(ctx);
        _ = try ymui.column_begin(ctx, @src(), .{ .width = .grow, .clip_x = true });
        _ = try ymui.label(ctx, @src(), title, .{ .role = .bold, .color = .strong });
        ymui.column_end(ctx);
        if (try ymui.IconButton.button(ctx, @src(), .close, .{
            .size = .medium,
            .tag = "end_session_close",
            .tooltip_text = "Close (Esc)",
            .accessible_label = "Close",
        })) return end.close(ctx);
    }
    {
        // The card's gap and this padding: 10 logical pixels under the title.
        _ = try ymui.column_begin(ctx, @src(), .{
            .width = inner,
            .gap = .sm,
            .padding_top = .toolbar_pad,
        });
        defer ymui.column_end(ctx);
        var why_buffer: [WHY_BYTES_MAX + 16]u8 = undefined;
        const why = std.mem.print(&why_buffer, "It is busy: {s}.", .{
            end.why_bytes[0..end.why_len],
        }) catch unreachable; // The buffer holds the longest reason.
        // The name line: the session's base name, which is its id for a host session.
        _ = try ymui.label(ctx, @src(), end.session_bytes[0..end.session_len], .{
            .role = .medium,
            .color = .strong,
        });
        _ = try ymui.label(ctx, @src(), why, .{ .role = .small });
        _ = try ymui.label(ctx, @src(), "Its running turn stops, its open questions are " ++
            "cancelled and its agent ends. Its history stays.", .{
            .role = .small,
            .color = .muted,
        });
    }
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = inner,
        .align_x = .end,
        .gap = .md,
        .padding_top = .md,
    });
    defer ymui.row_end(ctx);
    // Left to right, as Tab goes: End session, then Cancel, the default.
    if (try ymui.Button.draw(ctx, @src(), if (end.trash) "Move to Trash" else "End session", .{
        .tag = "end_session_end",
        .size = .large,
    })) {
        end.taken = .{
            .session_bytes = end.session_bytes,
            .session_len = end.session_len,
            .trash = end.trash,
        };
        return end.close(ctx);
    }
    if (try ymui.Button.draw(ctx, @src(), "Cancel", .{
        .tag = "end_session_cancel",
        .variant = .primary,
        .size = .large,
    })) return end.close(ctx);
    // A button that Tab focused takes Enter itself; else Enter is Cancel.
    if (ctx.focus != card) return;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*input| {
        if (input.handled or input.data != .key) continue;
        const key = input.data.key;
        if (key.code != .enter or !key.mods.is_none()) continue;
        ctx.handle(input, @src());
        return end.close(ctx);
    }
}

fn close(end: *EndSession, ctx: *Context) void {
    end.open = false;
    ctx.refresh(@src());
}
