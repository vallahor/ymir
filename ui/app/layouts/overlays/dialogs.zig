//! Extension dialog helpers: keyboard rules, focus targets, typing guard, scroll overflow
//! hints, right-to-left footer button placement, pending dialog cancellation, and session
//! attention notifications.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const state_file = @import("../../state/state.zig");

const wire = ymir_client.wire;
const Timeline = ymir_client.timeline.Timeline;
const Context = titan.Context;
const KeyEvent = titan.event.Key;
const assert = std.debug.assert;

pub const DIALOG_ROW: f32 = 26;
pub const DIALOG_ROWS: u32 = 6;
pub const DIALOG_CODE_LINES: u32 = 10;
pub const DIALOG_TYPING_GUARD_MS: u64 = 1500;
pub const NOTIFY_DONE_MS: u64 = 2000;
pub const ALERT_THROTTLE_MS: u64 = 1000;
pub const PENDING_CANCEL_MAX: u32 = 32;
pub const ALERT_BODY_BYTES_MAX: u32 = 256;

/// Focus widget target for the active dialog kind (src/gui/app_dialogs.odin:79).
pub const FocusTarget = enum(u8) {
    dlg,
    dlg_input,
    dlg_editor,
    ask,
    ask_answer,

    pub fn tag(target: FocusTarget) []const u8 {
        return switch (target) {
            .dlg => "dlg",
            .dlg_input => "dlg_input",
            .dlg_editor => "dlg_editor",
            .ask => "ask",
            .ask_answer => "ask_answer",
        };
    }

    const tag_map = std.StaticStringMap(FocusTarget).initComptime(.{
        .{ "dlg", .dlg },
        .{ "dlg_input", .dlg_input },
        .{ "dlg_editor", .dlg_editor },
        .{ "ask", .ask },
        .{ "ask_answer", .ask_answer },
    });

    pub fn is_dialog_tag(name: []const u8) bool {
        return tag_map.get(name) != null;
    }
};

/// Chooses the focus target for a dialog request (src/gui/app_dialogs.odin:79).
pub fn dialog_widget(kind: wire.RequestKind, is_ask: bool) FocusTarget {
    if (is_ask) return .ask;
    return switch (kind) {
        .input => .dlg_input,
        .editor => .dlg_editor,
        .confirm, .select, .tool, .command, .file_change => .dlg,
    };
}

/// Named keyboard shortcuts recognized by dialog cards (src/gui/app_dialogs.odin:195).
pub const DialogKey = enum(u8) {
    enter,
    cmd_enter,
    escape,
    tab,
    up,
    down,
    left,
    right,
};

/// Semantic action returned by `dialog_key` (src/agent/dialogs.odin:142).
pub const DialogOut = enum(u8) {
    none,
    cancel,
    deny,
    allow,
    option,
    submit,
    release,
};

/// Select highlight state; -1 means no option highlighted yet (src/agent/dialogs.odin:152).
pub const DialogNav = struct {
    hi: i32 = -1,
};

pub const DIALOG_NAV_START: DialogNav = .{ .hi = -1 };

/// Maps a key event to a named dialog shortcut (src/gui/app_dialogs.odin:195).
pub fn dialog_pressed(key: KeyEvent, target: DialogKey) bool {
    const cmd = key.mods.super or key.mods.ctrl;
    return switch (target) {
        .enter => key.code == .enter and !cmd and !key.mods.alt and !key.mods.shift,
        .cmd_enter => key.code == .enter and cmd,
        .escape => key.code == .escape and key.mods.is_none(),
        .tab => key.code == .tab and key.mods.is_none(),
        .up => key.code == .up and key.mods.is_none(),
        .down => key.code == .down and key.mods.is_none(),
        .left => key.code == .left and key.mods.is_none(),
        .right => key.code == .right and key.mods.is_none(),
    };
}

/// Pure dialog keyboard transition (src/agent/dialogs.odin:159).
/// A held repeat key only moves selection; it never submits or cancels.
pub fn dialog_key(
    kind: wire.RequestKind,
    is_ask: bool,
    nav: *DialogNav,
    key: DialogKey,
    n_options: u32,
    repeat: bool,
) DialogOut {
    if (repeat and key != .up and key != .down and key != .left and key != .right) return .none;
    if (is_ask) return .none;
    switch (key) {
        .escape => return if (kind == .confirm) .deny else .cancel,
        .tab => return .release,
        .up, .down => {
            if (kind == .select and n_options > 0) {
                const max_idx: i32 = @intCast(n_options - 1);
                if (nav.hi < 0) {
                    nav.hi = if (key == .down) 0 else max_idx;
                } else {
                    const delta: i32 = if (key == .down) 1 else -1;
                    nav.hi = std.math.clamp(nav.hi + delta, 0, max_idx);
                }
            }
        },
        .left, .right => {},
        .enter => switch (kind) {
            .confirm => return .allow,
            .select => {
                if (nav.hi >= 0 and @as(u32, @intCast(nav.hi)) < n_options) return .option;
            },
            .input => return .submit,
            .editor => return .none,
            .tool, .command, .file_change => return .none,
        },
        .cmd_enter => {
            if (kind == .editor or kind == .input) return .submit;
        },
    }
    return .none;
}

/// Option index chosen by typing a digit 1-9 in a select dialog, or null
/// (src/agent/dialogs.odin:203).
pub fn dialog_digit(codepoint: u21, n_options: u32) ?u32 {
    if (codepoint < '1' or codepoint > '9') return null;
    const index: u32 = @intCast(codepoint - '1');
    return if (index < n_options) index else null;
}

/// Keys act only in frames after the one that gave the card focus (src/agent/dialogs.odin:188).
pub fn dialog_keys_live(focused: bool, armed: bool) bool {
    return focused and armed;
}

/// Whether a confirm/select card takes composer keys while the composer is focused
/// (src/agent/dialogs.odin:196).
pub fn dialog_takes_composer_keys(
    kind: wire.RequestKind,
    is_ask: bool,
    composer_focused: bool,
    since_typed_ms: u64,
) bool {
    if (is_ask) return false;
    return (kind == .confirm or kind == .select) and
        composer_focused and
        since_typed_ms >= DIALOG_TYPING_GUARD_MS;
}

/// Time elapsed in ms since the composer last received input; maxInt(u64) if never typed
/// (src/gui/app_dialogs.odin:95).
pub fn dialog_since_typed(typed_ms: u64, now_ms: u64) u64 {
    if (typed_ms == 0) return std.math.maxInt(u64);
    return now_ms -| typed_ms;
}

/// Inputs that govern whether composer keys can be captured by a drawn dialog
/// (src/gui/app_dialogs.odin:103).
pub const CaptureContext = struct {
    has_dialog: bool,
    same_id: bool,
    kind: wire.RequestKind,
    is_ask: bool = false,
    composing: bool = false,
    queue_editing: bool = false,
    status_menu_open: bool = false,
    diff_menu_open: bool = false,
    composer_menu_open: bool = false,
    composer_focused: bool = false,
    typed_ms: u64 = 0,
    now_ms: u64 = 0,
};

/// Returns true when composer Enter/Esc/arrows/digits should answer the drawn dialog
/// (src/gui/app_dialogs.odin:103).
pub fn dialog_capture(c: CaptureContext) bool {
    if (!c.has_dialog or !c.same_id) return false;
    if (c.composing or c.queue_editing or c.status_menu_open or
        c.diff_menu_open or c.composer_menu_open)
    {
        return false;
    }
    return dialog_takes_composer_keys(
        c.kind,
        c.is_ask,
        c.composer_focused,
        dialog_since_typed(c.typed_ms, c.now_ms),
    );
}

/// Returns true when the dialog holds focus or captures composer keys
/// (src/gui/app_dialogs.odin:89).
pub fn dialog_focused(ctx: *const Context, target: FocusTarget, capture: bool) bool {
    if (capture) return true;
    const id = ctx.find_tag(target.tag()) orelse return false;
    return ctx.focus == id;
}

/// Records the latest focused composer key, paste, or text event (src/gui/app_dialogs.odin:113).
pub fn dialog_note_typing(typed_ms: *u64, ctx: *Context, composer_focused: bool) void {
    if (!composer_focused) return;
    for (ctx.frame_events()) |event| {
        if (event.handled) continue;
        switch (event.data) {
            .key, .paste, .compose => {
                typed_ms.* = ctx.now_ms;
                return;
            },
            else => {},
        }
    }
}

/// Restores composer focus and disarms the dialog when it leaves view
/// (src/gui/app_dialogs.odin:121).
pub fn dialog_blur(ctx: *Context, armed: *bool) void {
    inline for (std.enums.values(FocusTarget)) |target| {
        if (ctx.find_tag(target.tag())) |id| {
            if (ctx.focus == id) {
                ctx.focus = ctx.find_tag("prompt") orelse .none;
            }
        }
    }
    if (ctx.find_tag("card_input")) |id| {
        if (ctx.focus == id) {
            ctx.focus = ctx.find_tag("prompt") orelse .none;
        }
    }
    armed.* = false;
}

/// Measures a footer button width including its shortcut keycap (src/gui/app_dialogs.odin:456).
pub fn button_width(ctx: *const Context, label: []const u8, keycap: []const u8, scale: f32) f32 {
    const label_w = ctx.text_size(.ui, label).width;
    const key_w = if (keycap.len > 0) ctx.text_size(.small, keycap).width else 0;
    return @max(label_w + key_w + 36 * scale, 72 * scale);
}

/// Places a footer button from right to left and updates `cursor_x` (src/gui/app_dialogs.odin:461).
pub fn place_button(
    ctx: *const Context,
    row_y: f32,
    row_h: f32,
    cursor_x: *f32,
    label: []const u8,
    keycap: []const u8,
    scale: f32,
) titan.metrics.Rect {
    const w = button_width(ctx, label, keycap, scale);
    cursor_x.* -= w;
    const rect: titan.metrics.Rect = .{ .x = cursor_x.*, .y = row_y, .width = w, .height = row_h };
    cursor_x.* -= 8 * scale;
    return rect;
}

/// Draws the clickable "more ▾" hint when a scrolled dialog region has overflow below
/// (src/gui/app_dialogs.odin:178). Returns true when clicked and advances `scroll_offset`.
pub fn draw_more(
    ctx: *Context,
    scroll_offset: *f32,
    viewport_h: f32,
    content_h: f32,
    tag: []const u8,
) titan.context.Error!bool {
    if (scroll_offset.* >= content_h - viewport_h - 0.5) return false;
    const clicked = try titan.Button.draw(ctx, @src(), "more ▾", .{
        .tag = tag,
        .variant = .subtle,
        .size = .compact,
    });
    if (clicked) {
        const max_scroll = @max(0, content_h - viewport_h);
        scroll_offset.* = @min(scroll_offset.* + viewport_h * 0.8, max_scroll);
        ctx.refresh(@src());
    }
    return clicked;
}

/// Pending cancellation list collected when switching sessions or projects
/// (src/gui/app_dialogs.odin:75).
pub const PendingCancels = struct {
    pub const Entry = struct {
        session_bytes: [ymir_client.client.SESSION_ID_BYTES_MAX]u8 = undefined,
        session_len: u8 = 0,
        request_bytes: [128]u8 = undefined,
        request_len: u8 = 0,

        pub fn session(entry: *const Entry) []const u8 {
            return entry.session_bytes[0..entry.session_len];
        }

        pub fn request(entry: *const Entry) []const u8 {
            return entry.request_bytes[0..entry.request_len];
        }
    };

    items: [PENDING_CANCEL_MAX]Entry = undefined,
    count: u32 = 0,

    pub fn slice(list: *const PendingCancels) []const Entry {
        return list.items[0..list.count];
    }

    pub fn clear(list: *PendingCancels) void {
        list.count = 0;
    }

    /// Collects all currently open requests of `session` from `timeline` for cancellation.
    pub fn collect_open(list: *PendingCancels, session: []const u8, timeline: *const Timeline) u32 {
        if (session.len == 0 or session.len > ymir_client.client.SESSION_ID_BYTES_MAX) return 0;
        var added: u32 = 0;
        const details = timeline.rows.items(.detail);
        for (details, 0..) |detail, index| {
            if (list.count >= PENDING_CANCEL_MAX) break;
            switch (detail) {
                .request => |req| {
                    if (req.answer != .open) continue;
                    const id = timeline.row(@intCast(index)).id;
                    if (id.len == 0 or id.len > 128) continue;
                    var entry: Entry = .{
                        .session_len = @intCast(session.len),
                        .request_len = @intCast(id.len),
                    };
                    @memcpy(entry.session_bytes[0..session.len], session);
                    @memcpy(entry.request_bytes[0..id.len], id);
                    list.items[list.count] = entry;
                    list.count += 1;
                    added += 1;
                },
                else => {},
            }
        }
        return added;
    }
};

// ---- Session attention notifications (src/gui/app_dialogs.odin:516-629) ----

/// Snapshot of one session for attention detection (src/gui/app_dialogs.odin:541).
pub const NotifySnap = struct {
    busy: bool = false,
    dialogs: u32 = 0,
    settled: u64 = 0,
    aborted: bool = false,
    failed: bool = false,
    exited: bool = false,
    attention_only: bool = false,
};

/// Attention event emitted by `notify_step` (src/gui/app_dialogs.odin:550).
pub const NotifyKind = enum(u8) {
    none,
    input,
    failed,
    done,
};

/// Per-session attention watcher (src/gui/app_dialogs.odin:557).
pub const NotifyWatch = struct {
    last: NotifySnap = .{},
    seen: bool = false,
    done_at: u64 = 0,
};

/// Pure attention detector (src/gui/app_dialogs.odin:565).
/// First look only records baseline; questions and failures announce immediately;
/// a normal finish announces after `NOTIFY_DONE_MS` unless the run resumes;
/// Stop (aborted) and agent exit never announce.
pub fn notify_step(w: *NotifyWatch, now: NotifySnap, ms: u64) NotifyKind {
    const prev = w.last;
    w.last = now;
    if (!w.seen) {
        w.seen = true;
        return .none;
    }
    if (now.exited) {
        w.done_at = 0;
        return .none;
    }
    var kind: NotifyKind = .none;
    if (now.settled != prev.settled) {
        w.done_at = 0;
        if (now.failed and !now.aborted) {
            kind = .failed;
        } else if (!now.aborted and !now.attention_only) {
            w.done_at = ms +| NOTIFY_DONE_MS;
        }
    }
    if (now.busy or now.attention_only) w.done_at = 0;
    if (now.dialogs > prev.dialogs) kind = .input;
    if (kind == .none and w.done_at != 0 and ms >= w.done_at) {
        w.done_at = 0;
        kind = .done;
    }
    return kind;
}

/// Formats the alert notification body for a `NotifyKind` (src/gui/app_dialogs.odin:603).
pub fn format_alert_body(
    buffer: *[ALERT_BODY_BYTES_MAX]u8,
    kind: NotifyKind,
    dialog_title: []const u8,
) []const u8 {
    return switch (kind) {
        .none => "",
        .failed => "Run failed",
        .done => "Run finished",
        .input => blk: {
            const prefix = "Needs your answer: ";
            const avail = buffer.len - prefix.len;
            const clipped = titan.markdown.clip_utf8(dialog_title, avail);
            @memcpy(buffer[0..prefix.len], prefix);
            @memcpy(buffer[prefix.len .. prefix.len + clipped.len], clipped);
            break :blk buffer[0 .. prefix.len + clipped.len];
        },
    };
}

/// Checks whether the window is considered focused before notifying (src/gui/app_dialogs.odin:516).
/// Headless scripts are always treated as focused.
pub fn window_focused(headless: bool, input_focused: bool) bool {
    return headless or input_focused;
}

/// Action returned by `AlertState.evaluate` for the platform/window shell to perform.
pub const AlertAction = struct {
    flash: bool = false,
    system_notify: bool = false,
};

/// Throttled alert coordinator (src/gui/app_dialogs.odin:522).
pub const AlertState = struct {
    /// Optional YMIR_NOTIFY env override (1 -> .system, 0 -> .off).
    env_override: ?state_file.NotifyMode = null,
    last_alert_ms: u64 = 0,
    has_alerted: bool = false,

    const env_modes = std.StaticStringMap(state_file.NotifyMode).initComptime(.{
        .{ "1", .system },
        .{ "0", .off },
        .{ "off", .off },
        .{ "flash", .flash },
        .{ "system", .system },
    });

    pub fn parse_env(value: ?[]const u8) ?state_file.NotifyMode {
        const text = value orelse return null;
        return env_modes.get(text);
    }

    /// Evaluates whether to flash the window and/or emit a throttled system notification.
    pub fn evaluate(
        alert: *AlertState,
        setting: state_file.NotifyMode,
        focused: bool,
        background: bool,
        now_ms: u64,
    ) AlertAction {
        const mode = alert.env_override orelse setting;
        if (mode == .off or (!background and focused)) return .{};
        var out: AlertAction = .{ .flash = true };
        if (mode == .system) {
            if (!alert.has_alerted or now_ms -| alert.last_alert_ms >= ALERT_THROTTLE_MS) {
                alert.last_alert_ms = now_ms;
                alert.has_alerted = true;
                out.system_notify = true;
            }
        }
        return out;
    }
};

/// One pending notification emitted by `notify_tick` for the GUI shell to deliver.
pub const AlertNotice = struct {
    kind: NotifyKind = .none,
    background: bool = false,
    title_bytes: [128]u8 = undefined,
    title_len: u8 = 0,
    body_bytes: [ALERT_BODY_BYTES_MAX]u8 = undefined,
    body_len: u16 = 0,

    pub fn title(notice: *const AlertNotice) []const u8 {
        return notice.title_bytes[0..notice.title_len];
    }

    pub fn body(notice: *const AlertNotice) []const u8 {
        return notice.body_bytes[0..notice.body_len];
    }

    pub fn make(
        kind: NotifyKind,
        project_title: []const u8,
        dialog_title: []const u8,
        background: bool,
    ) AlertNotice {
        var out: AlertNotice = .{ .kind = kind, .background = background };
        const clipped_title = titan.markdown.clip_utf8(project_title, out.title_bytes.len);
        @memcpy(out.title_bytes[0..clipped_title.len], clipped_title);
        out.title_len = @intCast(clipped_title.len);
        const body_text = format_alert_body(&out.body_bytes, kind, dialog_title);
        out.body_len = @intCast(body_text.len);
        return out;
    }
};

/// Evaluates one open session's watch and schedules wake_at if a done grace timer is pending
/// (src/gui/app_dialogs.odin:594).
pub fn notify_tick_session(
    watch: *NotifyWatch,
    snap: NotifySnap,
    now_ms: u64,
    project_name: []const u8,
    newest_dialog_title: []const u8,
    background: bool,
    ctx: ?*Context,
) ?AlertNotice {
    const kind = notify_step(watch, snap, now_ms);
    if (watch.done_at != 0) {
        if (ctx) |c| c.wake_at(watch.done_at, @src());
    }
    if (kind == .none) return null;
    return AlertNotice.make(kind, project_name, newest_dialog_title, background);
}
