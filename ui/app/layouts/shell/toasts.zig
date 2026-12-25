//! The toasts: a stack of short notices at the bottom right of the frame, over the page and
//! under the menus, the newest at the bottom. An error toast has Copy (then "Copied") and ✕,
//! and goes after `ERROR_MS`; the pointer over the stack holds it. The disk toast says the
//! free space is low; its button offers to show what takes the space, and it stays until ✕.

const std = @import("std");
const titan = @import("titan");
const timeline_layout = @import("../../pages/chat/timeline/timeline_layout.zig");

const Context = titan.Context;
const RowView = @import("ymir_client").timeline.RowView;
const clip_utf8 = titan.markdown.clip_utf8;
const assert = std.debug.assert;

pub const Error = titan.context.Error;
const ColorToken = titan.command.ColorToken;
const elements = titan.elements;
const Element = elements.Element;
const Window = elements.Window;
const div = elements.div;
const ToastCard = titan.components.ToastCard;
const CutLabel = titan.components.CutLabel;

/// The most toasts in the list: with this many, `Toasts.drop_one` picks the one that a new one
/// replaces.
pub const TOAST_MAX: u32 = 4;
/// An error toast goes this long after it came.
pub const ERROR_MS: u64 = 8000;
/// An Undo toast stays this long (src/gui/app_toasts.odin:23).
pub const UNDO_MS: u64 = 5000;
/// A spend alert toast stays this long (src/gui/app_spend_watch.odin:13).
pub const SPEND_TOAST_MS: u64 = 30_000;
/// Recent errors kept for Settings → Recent errors (src/gui/app_toasts.odin:24).
pub const HISTORY_MAX: u32 = 20;
/// Maximum crash log files inspected during startup scan.
pub const CRASH_FILES_MAX: u32 = 4096;
/// The pointer over the stack keeps each toast at least this long.
pub const HOLD_MS: u64 = 1500;
/// A toast that stays until ✕.
pub const FOREVER_MS: u64 = 1 << 62;
/// A longer text shows its start.
pub const TEXT_BYTES_MAX: u32 = 512;
/// Keep the full path for Copy path, even if the card clips its label.
pub const PATH_BYTES_MAX: u32 = 4096;
/// Stored argument/cwd size for Undo actions.
pub const ARG_BYTES_MAX: u32 = 512;

/// The free space under which the disk toast comes, and over which it can come again.
pub const DISK_LOW: u64 = 20 << 30;
pub const DISK_OK: u64 = 22 << 30;
/// The free space is measured again after this long.
pub const DISK_CHECK_MS: u64 = 60_000;
/// The notices of a copy that did not reach the clipboard.
pub const COPY_TOO_LARGE = "Copy failed: the text is too large for the clipboard.";
pub const COPY_NO_MEMORY = "Copy failed: no memory for the text.";
pub const COPY_REFUSED = "Copy failed: the system clipboard refused the text.";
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
    /// Reversible action: "Undo (⌘Z)" and ✕ (src/gui/app_toasts.odin:98).
    undo,
};

/// Reversible action kind linked to a toast (src/gui/app_toasts.odin:28).
/// Repository (Git/jj) undo kinds are excluded per user decision zig-gui-tabs.
pub const UndoKind = enum(u8) {
    none,
    unhide_project,
    unhide_session,
    untrash_session,
    reopen_session,
    restore_layout,
    info,
    open_storage,

    pub fn is_undoable(kind: UndoKind) bool {
        return switch (kind) {
            .unhide_project,
            .unhide_session,
            .untrash_session,
            .reopen_session,
            .restore_layout,
            => true,
            .none, .info, .open_storage => false,
        };
    }
};

pub const ShortBuf = struct {
    bytes: [ARG_BYTES_MAX]u8 = undefined,
    len: u16 = 0,

    pub fn from(value: []const u8) ShortBuf {
        const clipped = clip_utf8(value, ARG_BYTES_MAX);
        var out: ShortBuf = .{ .len = @intCast(clipped.len) };
        @memcpy(out.bytes[0..clipped.len], clipped);
        return out;
    }

    pub fn slice(buf: *const ShortBuf) []const u8 {
        return buf.bytes[0..buf.len];
    }
};

pub const HistoryEntry = struct {
    bytes: [TEXT_BYTES_MAX]u8 = undefined,
    len: u16 = 0,

    pub fn text(entry: *const HistoryEntry) []const u8 {
        return entry.bytes[0..entry.len];
    }
};

/// Session reference saved before closing a session for close-view Undo
/// (src/gui/app_toasts.odin:244).
pub const ClosedRef = struct {
    path: ShortBuf = .{},
    cwd: ShortBuf = .{},
    title: ShortBuf = .{},
};

pub const Toast = struct {
    text_bytes: [PATH_BYTES_MAX]u8 = undefined,
    text_len: u16 = 0,
    /// Distinguish failures that differ only beyond the displayed text.
    tail_hash: ?u64 = null,
    kind: Kind,
    undo_kind: UndoKind = .none,
    arg: ShortBuf = .{},
    cwd: ShortBuf = .{},
    index: u32 = 0,
    /// The frame clock's time at which it goes.
    until_ms: u64,

    pub fn text(toast: *const Toast) []const u8 {
        return toast.text_bytes[0..toast.text_len];
    }
};

/// What a click or ⌘Z on a toast asks of the frame (src/gui/app_toasts.odin:118).
pub const Action = union(enum) {
    none,
    /// The disk toast's "See what takes it".
    open_storage,
    unhide_project: struct { cwd: ShortBuf, index: u32 },
    unhide_session: ShortBuf,
    untrash_session: struct { dest: ShortBuf, orig: ShortBuf },
    reopen_session: struct { path: ShortBuf, cwd: ShortBuf },
    /// The dock tree that a layout command replaced.
    restore_layout,
};

pub const Toasts = struct {
    /// The oldest first.
    list: [TOAST_MAX]Toast = undefined,
    count: u32 = 0,
    /// Recent errors for Settings → Recent errors, oldest first (src/gui/app_toasts.odin:53).
    history: [HISTORY_MAX]HistoryEntry = undefined,
    history_count: u32 = 0,
    /// The disk toast came, and the free space did not rise over `DISK_OK` since.
    disk_warned: bool = false,
    /// The live GUI sets this to its frame clock before it reads a batch of host events.
    live_ms: ?u64 = null,
    /// The oldest toasts that the last frame had no room to draw; their time does not run.
    waiting: u32 = 0,
    /// The frame clock's time of the last frame that left toasts to wait.
    waiting_ms: u64 = 0,
    card_seen: CardSeen = .{},
    /// The frames that `draw` still asks for so that the stack follows the card.
    card_frames: u8 = 0,

    pub fn items(toasts: *const Toasts) []const Toast {
        return toasts.list[0..toasts.count];
    }

    pub fn recent_errors(toasts: *const Toasts) []const HistoryEntry {
        return toasts.history[0..toasts.history_count];
    }

    /// Adds a toast at the bottom; with `TOAST_MAX` in the list, `drop_one` makes room.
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
                // `until_ms` counts from now: the wait before now must not come on top of it.
                toasts.waiting = @min(toasts.waiting, toasts.count - 1);
                return;
            }
        }
        if (toasts.count == TOAST_MAX) toasts.drop_one();
        assert(toasts.count < TOAST_MAX);
        var toast: Toast = .{
            .kind = kind,
            .undo_kind = switch (kind) {
                .failure => .none,
                .info, .success => .info,
                .disk => .open_storage,
                .undo => .none,
            },
            .until_ms = until_ms,
            .text_len = @intCast(shown.len),
            .tail_hash = tail_hash,
        };
        @memcpy(toast.text_bytes[0..shown.len], shown);
        toasts.list[toasts.count] = toast;
        toasts.count += 1;
    }

    /// The notice of a copy that did not reach the clipboard (A7).
    pub fn push_copy_failed(toasts: *Toasts, failure: titan.CopyFailure, now_ms: u64) void {
        toasts.push_error(switch (failure) {
            .too_large => COPY_TOO_LARGE,
            .out_of_memory => COPY_NO_MEMORY,
            .refused => COPY_REFUSED,
        }, now_ms);
    }

    /// An error toast that goes after `ERROR_MS` and appends to Recent errors history
    /// (src/gui/app_toasts.odin:81).
    pub fn push_error(toasts: *Toasts, text: []const u8, now_ms: u64) void {
        if (text.len == 0) return;
        const shown = clip_utf8(text, TEXT_BYTES_MAX);
        const same_last_hist = toasts.history_count > 0 and
            std.mem.eql(u8, toasts.history[toasts.history_count - 1].text(), shown);
        if (!same_last_hist) {
            if (toasts.history_count == HISTORY_MAX) {
                @memmove(toasts.history[0 .. HISTORY_MAX - 1], toasts.history[1..HISTORY_MAX]);
                toasts.history_count -= 1;
            }
            var entry: HistoryEntry = .{ .len = @intCast(shown.len) };
            @memcpy(entry.bytes[0..shown.len], shown);
            toasts.history[toasts.history_count] = entry;
            toasts.history_count += 1;
        }
        toasts.push(.failure, text, now_ms +| ERROR_MS);
    }

    /// Stores an Undo toast with its reversal data (src/gui/app_toasts.odin:98).
    pub fn push_undo(
        toasts: *Toasts,
        text: []const u8,
        undo_kind: UndoKind,
        arg: []const u8,
        cwd: []const u8,
        index: u32,
        now_ms: u64,
    ) void {
        // One tree is kept for a layout undo: an older layout toast cannot take back its command.
        if (undo_kind == .restore_layout) for (toasts.items(), 0..) |old, at| {
            if (old.undo_kind != .restore_layout) continue;
            toasts.remove(@intCast(at));
            break;
        };
        if (toasts.count == TOAST_MAX) toasts.drop_one();
        const shown = clip_utf8(text, TEXT_BYTES_MAX);
        var toast: Toast = .{
            .kind = .undo,
            .undo_kind = undo_kind,
            .arg = ShortBuf.from(arg),
            .cwd = ShortBuf.from(cwd),
            .index = index,
            .until_ms = now_ms +| UNDO_MS,
            .text_len = @intCast(shown.len),
        };
        @memcpy(toast.text_bytes[0..shown.len], shown);
        toasts.list[toasts.count] = toast;
        toasts.count += 1;
    }

    /// Shows a prompt-cache-loss info toast (src/gui/app_spend_watch.odin:47,
    /// src/i18n/i18n.odin:888).
    pub fn push_cache_loss(
        toasts: *Toasts,
        label: []const u8,
        rewrites: u32,
        now_ms: u64,
    ) void {
        const who = if (label.len > 0) label else "This session";
        var buf: [TEXT_BYTES_MAX]u8 = undefined;
        const suffix = " is losing its prompt cache: 4294967295 rewrites; monetary waste unknown";
        const name = clip_utf8(who, TEXT_BYTES_MAX - suffix.len);
        const msg = std.fmt.bufPrint(
            &buf,
            "{s} is losing its prompt cache: {d} rewrites; monetary waste unknown",
            .{ name, rewrites },
        ) catch return;
        toasts.push(.info, msg, now_ms +| SPEND_TOAST_MS);
    }

    /// Shows a startup crash log notice when unseen crash files exist
    /// (src/gui/app_toasts.odin:108).
    pub fn push_crash_notice(
        toasts: *Toasts,
        count: u32,
        newest_path: []const u8,
        now_ms: u64,
    ) void {
        if (count == 0 or newest_path.len == 0) return;
        var buf: [TEXT_BYTES_MAX]u8 = undefined;
        const msg = std.mem.print(&buf, "Ymir crashed ({d} new crash log): {s}", .{
            count,
            clip_utf8(newest_path, TEXT_BYTES_MAX - 48),
        }) catch return;
        toasts.push(.info, msg, now_ms +| ERROR_MS);
    }

    /// Executes and removes the action linked to toast `index` (src/gui/app_toasts.odin:118).
    pub fn undo_toast(toasts: *Toasts, index: u32) Action {
        assert(index < toasts.count);
        const toast = toasts.list[index];
        const action: Action = switch (toast.undo_kind) {
            .none, .info => .none,
            .unhide_project => .{ .unhide_project = .{ .cwd = toast.arg, .index = toast.index } },
            .unhide_session => .{ .unhide_session = toast.arg },
            .untrash_session => .{ .untrash_session = .{ .dest = toast.arg, .orig = toast.cwd } },
            .reopen_session => .{ .reopen_session = .{ .path = toast.arg, .cwd = toast.cwd } },
            .restore_layout => .restore_layout,
            .open_storage => .open_storage,
        };
        toasts.remove(index);
        return action;
    }

    /// Runs the newest Undo toast on ⌘Z when outside an active text edit
    /// (src/gui/app_toasts.odin:146). A toast that waits unseen keeps its action.
    pub fn undo_key(toasts: *Toasts, allow_undo: bool) Action {
        if (!allow_undo) return .none;
        var index = toasts.count;
        while (index > toasts.waiting) {
            index -= 1;
            if (toasts.list[index].undo_kind.is_undoable()) {
                return toasts.undo_toast(index);
            }
        }
        return .none;
    }

    /// Only newly completed items of the open session reach this path, never snapshot rows.
    /// `in_view`: the timeline shows the error, so a toast would be a second copy.
    pub fn observe_item(toasts: *Toasts, row: *const RowView, in_view: bool, now_ms: u64) void {
        switch (row.kind) {
            .agent_message => if (row.state == .failed and !in_view) {
                const reason = if (row.extra.len == 0) "Agent message failed" else row.extra;
                toasts.push_error(reason, now_ms);
            },
            // The failed answer after a retry_exhausted notice toasts the same error.
            .notice => if (row.body.len > 0 and row.detail.notice.code != .retry_exhausted) {
                var err_buf: [512]u8 = undefined;
                const condensed = timeline_layout.condense_error_notice(row.body, &err_buf);
                const shown = if (condensed.has_details) condensed.summary else row.body;
                switch (row.detail.notice.level) {
                    .info, .warning => toasts.push(.info, shown, now_ms +| ERROR_MS),
                    .@"error" => if (!in_view) toasts.push_error(shown, now_ms),
                }
            },
            else => {},
        }
    }

    /// Moves the end of each toast that waited since the last frame on by the time between.
    fn hold_waiting(toasts: *Toasts, now_ms: u64) void {
        assert(toasts.waiting <= toasts.count);
        const waited = now_ms -| toasts.waiting_ms;
        for (toasts.list[0..toasts.waiting]) |*toast| toast.until_ms +|= waited;
        toasts.waiting_ms = now_ms;
    }

    /// Makes room for a new toast: the oldest info goes. With no info in the list the oldest toast
    /// goes, but an error that waits unseen goes last.
    fn drop_one(toasts: *Toasts) void {
        assert(toasts.count > 0);
        for (toasts.items(), 0..) |*toast, at| {
            if (toast.kind == .info) return toasts.remove(@intCast(at));
        }
        var index: u32 = 0;
        while (index < toasts.waiting and toasts.list[index].kind == .failure) index += 1;
        toasts.remove(if (index < toasts.count) index else 0);
    }

    pub fn remove(toasts: *Toasts, index: u32) void {
        assert(index < toasts.count);
        if (index < toasts.waiting) toasts.waiting -= 1;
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

/// Chooses the session title for a close-view Undo toast (src/gui/app_toasts.odin:157).
pub fn closed_title(session_name: []const u8, cached_title: []const u8) []const u8 {
    if (session_name.len > 0) return session_name;
    return cached_title;
}

/// Captures a session reference and title before closing a view (src/gui/app_toasts.odin:244).
pub fn closing_ref(
    present: bool,
    session_file: []const u8,
    cwd: []const u8,
    session_name: []const u8,
    cached_title: []const u8,
) ?ClosedRef {
    if (!present or session_file.len == 0) return null;
    const raw_title = closed_title(session_name, cached_title);
    const title = if (raw_title.len > 0) raw_title else std.fs.path.stem(session_file);
    return .{
        .path = ShortBuf.from(session_file),
        .cwd = ShortBuf.from(cwd),
        .title = ShortBuf.from(title),
    };
}

/// Scans `dir` for unseen `.txt` crash files newer than `dir/seen` and updates `dir/seen`
/// (src/platform/crash_log.odin:90, src/gui/app_toasts.odin:108).
pub fn scan_unseen_crashes(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    dir_path: []const u8,
    newest_out: *[PATH_BYTES_MAX]u8,
) struct { count: u32, path: []const u8 } {
    var seen_buf: [256]u8 = undefined;
    const seen = blk: {
        const file = dir.openFile(io, "seen", .{}) catch break :blk "";
        defer file.close(io);
        const n = file.readPositionalAll(io, &seen_buf, 0) catch break :blk "";
        break :blk std.mem.trim(u8, seen_buf[0..n], "\r\n ");
    };
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var it = dir.iterate();
    var scanned: u32 = 0;
    while (scanned < CRASH_FILES_MAX) : (scanned += 1) {
        const entry = (it.next(io) catch break) orelse break;
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".txt")) continue;
        const copy = gpa.dupe(u8, entry.name) catch break;
        names.append(gpa, copy) catch {
            gpa.free(copy);
            break;
        };
    }
    if (names.items.len == 0) return .{ .count = 0, .path = "" };
    const less_than = struct {
        fn cmp(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.cmp;
    std.mem.sort([]u8, names.items, {}, less_than);
    var count: u32 = 0;
    for (names.items) |name| {
        if (std.mem.order(u8, name, seen) == .gt) count += 1;
    }
    if (count == 0) return .{ .count = 0, .path = "" };
    const newest = names.items[names.items.len - 1];
    if (dir.createFile(io, "seen", .{ .truncate = true })) |seen_file| {
        defer seen_file.close(io);
        seen_file.writeStreamingAll(io, newest) catch |err| {
            std.log.warn("Could not update crash seen marker: {t}", .{err});
        };
    } else |_| {}
    const full = std.mem.print(newest_out, "{s}/{s}", .{ dir_path, newest }) catch return .{
        .count = 0,
        .path = "",
    };
    return .{ .count = count, .path = full };
}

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

/// The lines of a failure, wrapped to the room of its card.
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
        var storage: [TEXT_BYTES_MAX + 1]titan.text_wrap.Piece = undefined;
        var pieces: std.ArrayList(titan.text_wrap.Piece) = .initBuffer(&storage);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            pieces.clearRetainingCapacity();
            titan.text_wrap.wrap_plain(.failing, ctx.measure.?, line, message.width, &pieces) catch
                unreachable; // All pieces fit in storage.
            for (pieces.items) |piece| {
                if (!message.add(line[piece.start..piece.end], limit)) return;
            }
        }
    }

    fn column(message: *const ErrorMessage) Element {
        const box = div().flex_col().w(.{ .fixed = message.width }).overflow_x_hidden();
        for (message.lines[0..message.count]) |line| {
            // The line must keep its slot even if the message contains an empty paragraph.
            const bytes = if (line.len == 0) " " else line;
            _ = box.child(elements.text(bytes).whitespace_nowrap().advance_width());
        }
        return box;
    }
};

/// The width that a card leaves for its text, beside its button (none if empty) and its close.
fn text_room(ctx: *const Context, width: f32, button: []const u8) f32 {
    const metrics = ctx.metrics;
    // The two paddings of the card (`ToastCard`), and the close.
    const edges = 2 * metrics.gap(.xl) + metrics.line;
    if (button.len == 0) return @max(0, width - edges - metrics.gap(.xl));
    const label = ctx.measure.?.label(.{ .role = .ui }, button);
    return @max(0, width - edges - 2 * metrics.gap(.lg) - metrics.text_width(label.width));
}

/// Wraps a failure to the width of its card, and makes the card tall enough for its lines.
fn error_card(ctx: *Context, card: *const Card, height: *f32, button: []const u8) ErrorMessage {
    const metrics = ctx.metrics;
    const measure = ctx.measure.?;
    const label = measure.label(.{ .role = .ui }, button);
    const padding = 2 * metrics.gap(.md);
    const count_float: f32 = @floatFromInt(card.count);
    const room = @max(0, metrics.size.height - card.lift_y - metrics.gap(.xxl) - card.top_y -
        (count_float - 1) * metrics.gap(.md));
    const rows = @floor((room / count_float - padding) / label.height);
    const limit: u8 = @intFromFloat(std.math.clamp(rows, 1, ERROR_LINES_MAX));
    var message: ErrorMessage = .{ .width = text_room(ctx, card.width, button) };
    message.wrap(ctx, card.toast.text(), limit);
    const line_count: f32 = @floatFromInt(message.count);
    height.* = @max(height.*, label.height * line_count + padding);
    return message;
}

/// The open card as the stack last saw it. Its box is that of the build before, and the card can
/// build a frame two times.
const CardSeen = struct {
    id: ?titan.Id = null,
    top: ?f32 = null,
    size: titan.metrics.Size = .{ .width = 0, .height = 0 },
};
const CARD_FRAMES_MAX = 2;

/// Asks for a frame after a change of the card: the stack must not stay at the old place.
fn follow_card(toasts: *Toasts, ctx: *Context, top: ?f32) void {
    const seen: CardSeen = .{ .id = ctx.find_tag("card"), .top = top, .size = ctx.metrics.size };
    if (!std.meta.eql(toasts.card_seen, seen)) {
        toasts.card_seen = seen;
        toasts.card_frames = CARD_FRAMES_MAX;
    }
    if (toasts.card_frames == 0) return;
    toasts.card_frames -= 1;
    ctx.refresh(@src());
}

/// The top of the open question or approval card when it is under the toasts.
fn popup_card_top(ctx: *const Context, toast_width: f32) ?f32 {
    const box = ctx.box_of(ctx.find_tag("card") orelse return null) orelse return null;
    const toasts_x = ctx.metrics.size.width - toast_width - ctx.metrics.gap(.xxl);
    return if (box.x + box.width > toasts_x) box.y else null;
}

/// The highest base of a lifted stack: over it the toasts would cover the tab bar.
fn base_y_min(ctx: *const Context) f32 {
    return 8 * ctx.metrics.line;
}

/// The highest top of a stack above an open card: the top inset of the window, or the tab bar.
fn stack_top_y(ctx: *const Context) f32 {
    const inset = ctx.metrics.gap(.xxl);
    const bar_id = ctx.find_tag("center_tabs") orelse ctx.find_tag("title") orelse return inset;
    const tabs = ctx.box_of(bar_id) orelse return inset;
    return @max(inset, tabs.y + tabs.height);
}

/// How many toasts fit between `top_y` and `base_y`.
fn toasts_above(ctx: *const Context, top_y: f32, base_y: f32) u32 {
    if (base_y < base_y_min(ctx)) return 0;
    const gap = ctx.metrics.gap(.md);
    const rows = @floor((base_y - top_y + gap) / (ToastCard.height(ctx) + gap));
    return @intFromFloat(std.math.clamp(rows, 0, @as(f32, @floatFromInt(TOAST_MAX))));
}

/// Computes the bottom-edge Y for the toast stack so it clears the open question or approval
/// card, or the composer when the composer extends beneath the bottom-right corner
/// (src/gui/app_toasts.odin:175).
pub fn stack_base_y(ctx: *const Context, toast_width: f32) f32 {
    const margin = ctx.metrics.gap(.xxl);
    const gap = ctx.metrics.gap(.md);
    const base = ctx.metrics.size.height - margin;
    if (popup_card_top(ctx, toast_width)) |top| return @min(base, top - gap);
    const composer_id = ctx.find_tag("composer_area") orelse
        ctx.find_tag("prompt_card") orelse return base;
    const c = ctx.box_of(composer_id) orelse return base;
    if (c.x + c.width > ctx.metrics.size.width - toast_width - margin and
        c.y < base and c.y - gap >= base_y_min(ctx))
    {
        return @min(base, c.y - gap);
    }
    return base;
}

/// Opens the stack at the right edge with its last card on `base_y`, and tells whether the
/// pointer is on it. The box of the stack takes the pointer, so it ends at `base_y`: a control
/// below it stays usable. Pair with `ctx.layer_pop()`.
fn open_stack(ctx: *Context, base_y: f32) Error!bool {
    const pixel = ctx.metrics.unit == .pixel;
    const stack_id = try ctx.make_id(@src(), .none);
    var tree = elements.open(ctx);
    defer tree.close();
    var frame = try tree.begin(ctx, div().at(@src()).anchored().left(0).top(0).layer(.toast)
        .pointer_passthrough().justify_end().items_end()
        .w(.{ .fixed = ctx.metrics.size.width })
        .h(.{ .fixed = if (pixel) base_y else ctx.metrics.size.height }));
    errdefer frame.end(ctx);
    const box = div().with_id(stack_id).tag("toasts").flex_col().gap(.md);
    const stack = try frame.begin(ctx, if (pixel) box.p(.xxl).pb(.none) else box.p(.sm));
    errdefer stack.end(ctx);
    try ctx.layer_push(.toast, stack_id, 2, false, .except_scroll);
    const last = ctx.box_of(stack_id) orelse return false;
    return ctx.hovered(.{ .id = stack_id, .box = last, .layer = .toast });
}

/// The pointer over the stack holds its toasts, even on the frame when their time runs out.
/// Above an open card only the newest toasts that fit show, so that no toast covers a control of
/// the card; the others wait until there is room.
pub fn draw(toasts: *Toasts, ctx: *Context) Error!Action {
    const now = ctx.now_ms;
    if (toasts.count == 0) return .none;
    const pixel = ctx.metrics.unit == .pixel;
    const toast_w = if (pixel) ToastCard.width(ctx) else 40;
    const default_base = ctx.metrics.size.height - ctx.metrics.gap(if (pixel) .xxl else .xl);
    const base_y = if (pixel) stack_base_y(ctx, toast_w) else default_base;
    const lift_y = if (pixel and base_y < default_base) default_base - base_y else 0;
    const card_top = if (pixel) popup_card_top(ctx, toast_w) else null;
    if (pixel) follow_card(toasts, ctx, card_top);
    const top_y = if (card_top != null) stack_top_y(ctx) else ctx.metrics.gap(.xxl);
    const shown_max = if (card_top != null) toasts_above(ctx, top_y, base_y) else TOAST_MAX;
    toasts.hold_waiting(now);
    if (shown_max == 0) {
        toasts.waiting = toasts.count;
        return .none;
    }
    const held = try open_stack(ctx, base_y);
    var index = toasts.count;
    while (index > 0) {
        index -= 1;
        const toast = &toasts.list[index];
        if (held) toast.until_ms = @max(toast.until_ms, now + HOLD_MS);
        if (now >= toast.until_ms) toasts.remove(index);
    }
    if (toasts.count == 0) ctx.refresh(@src());
    var action: Action = .none;
    var undo_at: ?u32 = null;
    var removed: ?u32 = null;
    const first = toasts.count -| shown_max;
    toasts.waiting = first;
    for (toasts.list[first..toasts.count], first..) |*toast, index_usize| {
        const at: u32 = @intCast(index_usize);
        if (toast.until_ms < FOREVER_MS) ctx.wake_at(toast.until_ms, @src());
        var card: Card = .{
            .toast = toast,
            .at = at,
            .count = toasts.count - first,
            .width = toast_w,
            .lift_y = lift_y,
            .top_y = top_y,
        };
        try elements.mount(ctx, Card, &card, Card.render);
        switch (card.pressed) {
            .none => {},
            .close => removed = at,
            .button => switch (toast.kind) {
                .failure, .success => unreachable, // Clipboard handles copy actions.
                .disk => {
                    action = .open_storage;
                    removed = at;
                },
                .undo => undo_at = at,
                .info => unreachable, // There is no button.
            },
        }
    }
    ctx.layer_pop();
    if (undo_at) |at| {
        action = toasts.undo_toast(at);
        ctx.refresh(@src());
    } else if (removed) |at| {
        toasts.remove(at);
        ctx.refresh(@src());
    }
    return action;
}

/// One card of the stack; its listener records the control that was pressed.
const Card = struct {
    toast: *const Toast,
    at: u32,
    count: u32,
    width: f32,
    lift_y: f32,
    /// The highest top that the stack may take.
    top_y: f32,
    pressed: Press = .none,
    /// The text that fits in one line, until the frame has it.
    line_buffer: [CutLabel.LINE_BYTES_MAX]u8 = undefined,

    const Press = enum(u32) { none, button, close };

    fn render(card: *Card, window: *Window, cx: *elements.Cx(Card)) Element {
        const ctx = window.context();
        const toast = card.toast;
        const border: ColorToken = switch (toast.kind) {
            .failure => .danger,
            .success => .success,
            .info, .disk, .undo => .border_focus,
        };
        const button: []const u8 = switch (toast.kind) {
            .failure => "Copy",
            .success => "Copy path",
            .disk => "See what takes it",
            .undo => "Undo (⌘Z)",
            .info => "",
        };
        const box = ToastCard.new(ctx, border).key(card.at);
        var cut = false;
        if (ctx.metrics.unit == .cell) {
            _ = box.child(ToastCard.message(toast.text()));
        } else if (toast.kind == .failure) {
            var height = ToastCard.height(ctx);
            const column = error_card(ctx, card, &height, button).column();
            _ = box.child(column).h(.{ .fixed = height });
        } else {
            const room = text_room(ctx, card.width, button);
            const line = CutLabel.cut_end(ctx, .ui, toast.text(), room, &card.line_buffer);
            cut = line.cut;
            _ = box.child(ToastCard.message(line.text));
        }
        if (cut or toast.kind == .failure or toast.kind == .info) {
            _ = box.tooltip_with(toast.text(), .{ .side = .above });
        }
        switch (toast.kind) {
            .failure => _ = box.child(
                titan.Clipboard.action(toast.text(), button).tag("toast_button"),
            ),
            .success => _ = box.child(
                titan.Clipboard.action(toast.text(), button).tag("toast_button"),
            ),
            .disk => {
                const listener = cx.listener_with(press, @backingInt(Press.button));
                _ = box.child(
                    ToastCard.action(ctx, "toast_button", button).on_click(listener),
                );
            },
            .undo => {
                const listener = cx.listener_with(press, @backingInt(Press.button));
                _ = box.child(
                    ToastCard.action(ctx, "toast_button", button).on_click(listener),
                );
            },
            .info => {},
        }
        const close = ToastCard.close(ctx, "toast_x").tooltip_with("Dismiss", .{ .side = .above });
        return box.child(close.on_click(cx.listener_with(press, @backingInt(Press.close))));
    }

    fn press(card: *Card, cx: *elements.Cx(Card)) void {
        card.pressed = @fromBackingInt(cx.tag());
    }
};

/// Settings → Recent errors section: newest first, each with Copy (src/gui/app_toasts.odin:224).
pub fn draw_recent_errors(toasts: *const Toasts, ctx: *Context) Error!void {
    try titan.components.SectionHeader.new("Recent errors").show(ctx, @src());
    const hist = toasts.recent_errors();
    if (hist.len == 0) {
        _ = try titan.label(ctx, @src(), "No errors yet", .{
            .tag = "recent_errors_empty",
            .color = .muted,
            .role = .small,
        });
        return;
    }
    var index = hist.len;
    while (index > 0) {
        index -= 1;
        try draw_recent_error_row(ctx, @intCast(index), hist[index].text());
    }
}

/// Draws one recent error row in Settings → Recent errors (src/gui/app_toasts.odin:233).
fn draw_recent_error_row(ctx: *Context, index: u32, err_text: []const u8) Error!void {
    var tree = elements.open(ctx);
    defer tree.close();
    const text = elements.text(err_text).text_role(.small).text_color(.danger).whitespace_nowrap();
    const row = try tree.begin(ctx, div().key(index).tag("recent_error_row").w(.grow).p(.sm)
        .gap(.md).items_center().bg(.surface).border(.thin).border_color(.border).rounded(.round)
        .child(div().w(.grow).overflow_x_hidden().child(text)));
    defer row.end(ctx);
    _ = try titan.Clipboard.draw(ctx, @src(), err_text, .{
        .key = .{ .number = index },
        .tag = "copy_err",
        .show_label = true,
    });
}

// reference: src/gui/app_toasts.odin:216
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
    var testing: titan.testing.Testing = .init(gpa, .cells(80, 24));
    defer testing.deinit();
    _ = try testing.settle(ctx, &screen);
    try std.testing.expect(std.mem.find(u8, testing.recorded(), "Copy path") != null);
    try testing.click_tag(ctx, "toast_button");
    const clicked_at = testing.clock_ms;
    const frame = try titan.renderer.run_frame(ctx, &testing, &screen);
    try std.testing.expectEqualStrings(path, frame.bytes(frame.extras.clipboard.?));
    _ = try testing.settle(ctx, &screen);
    try std.testing.expect(std.mem.find(u8, testing.recorded(), "\"Copied\"") != null);
    testing.clock_ms = clicked_at + titan.Clipboard.FEEDBACK_MS;
    _ = try testing.settle(ctx, &screen);
    try std.testing.expect(std.mem.find(u8, testing.recorded(), "\"Copy path\"") != null);
}

// no reference test: git grep -n retry_exhausted a0301b53d -- src/gui (none). The failed answer
// after the notice carries the same error (providers/transport.zig fail: retry_end, then error).
test "toasts: a retry_exhausted notice gives no toast; the failed answer after it gives one" {
    const client = @import("ymir_client");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var timeline: client.timeline.Timeline = .init(std.testing.allocator);
    defer timeline.deinit();
    const json = "{\"snapshot_seq\":1,\"session\":{\"id\":\"s\",\"status\":\"idle\"," ++
        "\"last_seq\":1},\"items\":[{\"id\":\"n\",\"kind\":\"notice\"," ++
        "\"status\":\"completed\",\"data\":{\"level\":\"error\",\"code\":\"retry_exhausted\"," ++
        "\"text\":\"retries exhausted (transient): down\"}},{\"id\":\"a\"," ++
        "\"kind\":\"agent_message\",\"status\":\"failed\",\"data\":{\"text\":\"\"," ++
        "\"x-ymir/error\":\"down [transient: gave up after 4 retries]\"}}]}";
    const Snapshot = client.wire.Snapshot;
    const snapshot = try std.json.parseFromSliceLeaky(Snapshot, arena.allocator(), json, .{});
    try timeline.load(arena.allocator(), snapshot);
    var toasts: Toasts = .{};
    toasts.observe_item(&timeline.row(0), false, 0);
    try std.testing.expectEqual(0, toasts.count);
    toasts.observe_item(&timeline.row(1), true, 0);
    try std.testing.expectEqual(0, toasts.count);
    toasts.observe_item(&timeline.row(1), false, 0);
    try std.testing.expectEqual(1, toasts.count);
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

test "toasts: a new toast drops one that was seen before an error that waits unseen" {
    var toasts: Toasts = .{};
    toasts.push_error("unseen", 0);
    toasts.push(.info, "also unseen", 100);
    toasts.push(.info, "seen", 100);
    toasts.push(.info, "newest", 100);
    toasts.waiting = 2;
    toasts.push(.info, "next", 100);
    try std.testing.expectEqual(TOAST_MAX, toasts.count);
    try std.testing.expectEqualStrings("unseen", toasts.items()[0].text());
    try std.testing.expectEqualStrings("seen", toasts.items()[1].text());
    try std.testing.expectEqual(1, toasts.waiting);
}

test "toasts: an info goes before an error that no frame drew yet" {
    var toasts: Toasts = .{};
    toasts.push_error("unseen", 0);
    for (0..TOAST_MAX) |_| toasts.push(.info, "news", 100);
    try std.testing.expectEqual(TOAST_MAX, toasts.count);
    try std.testing.expectEqualStrings("unseen", toasts.items()[0].text());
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

/// Per-session prompt-cache-loss detector (src/spend/spend.odin:49-52, 122-128, 188-227).
pub const CacheWatch = struct {
    /// A miss writes more than this many tokens while reading under half of the prior turn.
    pub const MISS_WRITE: i64 = 40_000;
    /// Rolling window of recent answers inspected per session.
    pub const WINDOW: u32 = 20;
    /// Misses within `WINDOW` that trigger the one-shot alert.
    pub const ALERT_MISSES: u32 = 3;
    /// Bounded number of tracked sessions.
    pub const SESSIONS_MAX: u32 = 64;
    const ID_BYTES_MAX: u32 = 64;

    const Entry = struct {
        id_bytes: [ID_BYTES_MAX]u8 = undefined,
        id_len: u8 = 0,
        prev_cache_read: i64 = 0,
        prev_cache_write: i64 = 0,
        seen: u32 = 0,
        ring: [WINDOW]bool = @splat(false),
        alerted: bool = false,

        fn id(entry: *const Entry) []const u8 {
            return entry.id_bytes[0..entry.id_len];
        }
    };

    entries: [SESSIONS_MAX]Entry = undefined,
    count: u32 = 0,

    /// Records one answer's cache read/write token counts for `session_id`.
    /// Returns the recent miss count the first time the session reaches `ALERT_MISSES`.
    pub fn observe(
        watch: *CacheWatch,
        session_id: []const u8,
        cache_read: i64,
        cache_write: i64,
    ) ?u32 {
        if (session_id.len == 0 or session_id.len > ID_BYTES_MAX) return null;
        const entry = watch.find_or_add(session_id) orelse return null;
        const read = @max(0, cache_read);
        const write = @max(0, cache_write);
        const prev_total = entry.prev_cache_read +| entry.prev_cache_write;
        const is_miss = entry.seen > 0 and write > MISS_WRITE and read *| 2 < prev_total;
        entry.ring[entry.seen % WINDOW] = is_miss;
        entry.prev_cache_read = read;
        entry.prev_cache_write = write;
        entry.seen +|= 1;
        if (entry.alerted) return null;
        const limit = @min(entry.seen, WINDOW);
        var misses: u32 = 0;
        for (0..limit) |i| {
            if (entry.ring[i]) misses += 1;
        }
        if (misses < ALERT_MISSES) return null;
        entry.alerted = true;
        return misses;
    }

    fn find_or_add(watch: *CacheWatch, session_id: []const u8) ?*Entry {
        for (watch.entries[0..watch.count]) |*entry| {
            if (std.mem.eql(u8, entry.id(), session_id)) return entry;
        }
        if (watch.count >= SESSIONS_MAX) return null;
        const slot = &watch.entries[watch.count];
        slot.* = .{ .id_len = @intCast(session_id.len) };
        @memcpy(slot.id_bytes[0..session_id.len], session_id);
        watch.count += 1;
        return slot;
    }
};

test "toasts: size texts" {
    var buffer: [SIZE_BYTES_MAX]u8 = undefined;
    try std.testing.expectEqualStrings("1.5 GB", size_text(&buffer, 3 << 29));
    try std.testing.expectEqualStrings("12.0 MB", size_text(&buffer, 12 << 20));
    try std.testing.expectEqualStrings("1 KB", size_text(&buffer, 1));
    try std.testing.expectEqualStrings("0 KB", size_text(&buffer, 0));
}

test "toasts: CacheWatch rolling window and session cap" {
    var watch: CacheWatch = .{};
    // Cold start + 2 misses, then 19 healthy turns evict the 2 misses from WINDOW (20).
    try std.testing.expectEqual(null, watch.observe("s1", 0, 50_000));
    try std.testing.expectEqual(null, watch.observe("s1", 0, 50_000));
    try std.testing.expectEqual(null, watch.observe("s1", 0, 50_000));
    for (0..CacheWatch.WINDOW) |_| {
        try std.testing.expectEqual(null, watch.observe("s1", 50_000, 1_000));
    }
    // Two new misses still stay under ALERT_MISSES.
    try std.testing.expectEqual(null, watch.observe("s1", 0, 50_000));
    try std.testing.expectEqual(null, watch.observe("s1", 0, 50_000));
    // Third miss fires once.
    try std.testing.expectEqual(@as(?u32, 3), watch.observe("s1", 0, 50_000));
    try std.testing.expectEqual(null, watch.observe("s1", 0, 50_000));

    // Boundary: cache_write == MISS_WRITE and cache_read * 2 == prev are not misses.
    try std.testing.expectEqual(null, watch.observe("s2", 0, 60_000));
    try std.testing.expectEqual(null, watch.observe("s2", 30_000, 50_000));
    try std.testing.expectEqual(null, watch.observe("s2", 0, CacheWatch.MISS_WRITE));
    try std.testing.expectEqual(null, watch.observe("s2", 0, CacheWatch.MISS_WRITE));
    try std.testing.expectEqual(null, watch.observe("s2", 0, CacheWatch.MISS_WRITE));
}

test "toasts: observe_item condenses retry proxy JSON notices without leaking raw payload" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: @import("ymir_client").timeline.Timeline = .init(std.testing.allocator);
    defer timeline.deinit();
    const payload =
        "{\"snapshot_seq\":1,\"session\":{\"id\":\"s\",\"status\":\"running\",\"last_seq\":1}," ++
        "\"items\":[{\"id\":\"n\",\"kind\":\"notice\",\"status\":\"completed\",\"data\":{" ++
        "\"level\":\"warning\",\"text\":\"Retrying in 2s (attempt 1 of 10): 502 " ++
        "{\\\"error\\\":\\\"acp-proxy failure: upstream-reset\\\"," ++
        "\\\"upstreamFailure\\\":{\\\"code\\\":\\\"ECONNRESET\\\"," ++
        "\\\"hint\\\":\\\"upstream/network reset before the response — " ++
        "check upstream\\\"}}\"}}]}";
    const snap = try std.json.parseFromSliceLeaky(
        @import("ymir_client").wire.Snapshot,
        arena,
        payload,
        .{ .ignore_unknown_fields = true },
    );
    try timeline.load(arena, snap);

    var toasts: Toasts = .{};
    toasts.observe_item(&timeline.row(0), false, 100);
    try std.testing.expectEqual(@as(u32, 1), toasts.count);
    const shown = toasts.items()[0].text();
    try std.testing.expect(
        std.mem.find(u8, shown, "retry 1/10: 502 · upstream/network reset") != null,
    );
    try std.testing.expect(std.mem.find(u8, shown, "acp-proxy failure") == null);
}
