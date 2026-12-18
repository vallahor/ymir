//! Native OS desktop notification bridge (L0): dispatches `titan.overlays.NativeNotice`
//! without blocking the GUI thread across platforms:
//! - macOS (`builtin.os.tag == .macos`): safe AppKit / Objective-C runtime dispatch with a strict
//!   headless guard so tests and headless runs never emit real OS notifications.
//! - Windows (`builtin.os.tag == .windows`): `shell32.Shell_NotifyIconW` with bounded UTF-16
//!   conversion into `NOTIFYICONDATAW` (`szInfoTitle[64]`, `szInfo[256]`) and zero overflows.
//! - Linux (`builtin.os.tag == .linux`): non-blocking `org.freedesktop.Notifications.Notify` over
//!   dynamically loaded `libdbus-1.so.3` with UTF-8-safe truncation, urgency hint byte, and clean
//!   fallback when `libdbus-1.so.3` or the session bus is absent.

const std = @import("std");
const builtin = @import("builtin");
const titan = @import("titan");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const log = std.log.scoped(.native_notify);

pub const notifications = titan.overlays.notifications;
pub const NativeNotice = titan.overlays.NativeNotice;
pub const NotificationQueue = titan.overlays.NotificationQueue;
pub const Urgency = NativeNotice.Urgency;
pub const Severity = notifications.Severity;
pub const NoticeId = notifications.NoticeId;

/// Closed set of supported native OS notification backends.
pub const Backend = enum(u8) {
    macos_user_notification,
    windows_shell_notify,
    linux_dbus_notify,
    noop,

    pub fn native() Backend {
        return switch (builtin.os.tag) {
            .macos => .macos_user_notification,
            .windows => .windows_shell_notify,
            .linux => .linux_dbus_notify,
            else => .noop,
        };
    }
};

/// Closed set of dispatch outcomes returned by `Bridge.dispatch`.
pub const DispatchStatus = enum(u8) {
    dispatched,
    suppressed_headless,
    fallback_unavailable,
    noop,
};

pub const DispatchResult = struct {
    backend: Backend,
    status: DispatchStatus,
    urgency: Urgency,
    replaces_id: u32 = 0,
};

/// Win32 `Shell_NotifyIconW` message constants.
pub const WIN32_NIM_ADD: u32 = 0x00000000;
pub const WIN32_NIM_MODIFY: u32 = 0x00000001;
pub const WIN32_NIM_DELETE: u32 = 0x00000002;

/// Win32 `NOTIFYICONDATAW.uFlags` constants.
pub const WIN32_NIF_MESSAGE: u32 = 0x00000001;
pub const WIN32_NIF_ICON: u32 = 0x00000002;
pub const WIN32_NIF_TIP: u32 = 0x00000004;
pub const WIN32_NIF_INFO: u32 = 0x00000010;

/// Win32 `NOTIFYICONDATAW.dwInfoFlags` icon and sound constants.
pub const WIN32_NIIF_NONE: u32 = 0x00000000;
pub const WIN32_NIIF_INFO: u32 = 0x00000001;
pub const WIN32_NIIF_WARNING: u32 = 0x00000002;
pub const WIN32_NIIF_ERROR: u32 = 0x00000003;
pub const WIN32_NIIF_NOSOUND: u32 = 0x00000010;

/// Fixed UTF-16 field capacities in Win32 `NOTIFYICONDATAW`.
pub const WIN32_TIP_UNITS_MAX: usize = 128;
pub const WIN32_INFO_UNITS_MAX: usize = 256;
pub const WIN32_TITLE_UNITS_MAX: usize = 64;

/// Desktop Notifications Specification (freedesktop.org) urgency hint byte values.
pub const DBUS_URGENCY_LOW: u8 = 0;
pub const DBUS_URGENCY_NORMAL: u8 = 1;
pub const DBUS_URGENCY_CRITICAL: u8 = 2;

/// Bounded UTF-8 payload limits for Linux `org.freedesktop.Notifications.Notify`.
pub const DBUS_SUMMARY_BYTES_MAX: usize = 96;
pub const DBUS_BODY_BYTES_MAX: usize = 256;
pub const DBUS_TAG_BYTES_MAX: usize = 64;

/// Win32 `NOTIFYICONDATAW` structure (Shell32 v6+ layout).
pub const NotifyIconDataW = extern struct {
    cb_size: u32 = @sizeOf(NotifyIconDataW),
    hwnd: ?*anyopaque = null,
    uid: u32 = 1,
    uflags: u32 = 0,
    ucallback_message: u32 = 0,
    hicon: ?*anyopaque = null,
    sz_tip: [WIN32_TIP_UNITS_MAX]u16 = @splat(0),
    dw_state: u32 = 0,
    dw_state_mask: u32 = 0,
    sz_info: [WIN32_INFO_UNITS_MAX]u16 = @splat(0),
    u_timeout_or_version: u32 = 0,
    sz_info_title: [WIN32_TITLE_UNITS_MAX]u16 = @splat(0),
    dw_info_flags: u32 = 0,
    guid_item: [16]u8 = @splat(0),
    hballoon_icon: ?*anyopaque = null,
};

/// Normalized macOS notification payload.
pub const MacosPayload = struct {
    title: []const u8,
    body: []const u8,
    tag: []const u8,
    play_default_sound: bool,
};

/// Normalized Linux `org.freedesktop.Notifications.Notify` payload with NUL-terminated storage.
pub const DbusPayload = struct {
    app_name: [:0]const u8 = "Ymir",
    app_icon: [:0]const u8 = "ymir",
    replaces_id: u32 = 0,
    summary_buf: [DBUS_SUMMARY_BYTES_MAX + 1]u8 = @splat(0),
    summary_len: usize = 0,
    body_buf: [DBUS_BODY_BYTES_MAX + 1]u8 = @splat(0),
    body_len: usize = 0,
    tag_buf: [DBUS_TAG_BYTES_MAX + 1]u8 = @splat(0),
    tag_len: usize = 0,
    urgency_byte: u8 = DBUS_URGENCY_NORMAL,
    expire_timeout_ms: i32 = -1,

    pub fn summary(payload: *const DbusPayload) [:0]const u8 {
        return payload.summary_buf[0..payload.summary_len :0];
    }

    pub fn body(payload: *const DbusPayload) [:0]const u8 {
        return payload.body_buf[0..payload.body_len :0];
    }

    pub fn tag(payload: *const DbusPayload) [:0]const u8 {
        return payload.tag_buf[0..payload.tag_len :0];
    }
};

/// Environment snapshot evaluated by `is_headless_from_env` across platforms.
pub const HeadlessEnv = struct {
    ymir_headless: ?[]const u8 = null,
    ymir_headless_real: ?[]const u8 = null,
    ci: ?[]const u8 = null,
    display: ?[]const u8 = null,
    wayland_display: ?[]const u8 = null,
};

fn is_truthy_env(value: ?[]const u8) bool {
    const slice = value orelse return false;
    if (slice.len == 0) return false;
    if (slice.len == 1 and slice[0] == '0') return false;
    if (std.ascii.eqlIgnoreCase(slice, "false")) return false;
    if (std.ascii.eqlIgnoreCase(slice, "no")) return false;
    if (std.ascii.eqlIgnoreCase(slice, "off")) return false;
    return true;
}

fn has_nonempty_env(value: ?[]const u8) bool {
    const slice = value orelse return false;
    return slice.len > 0;
}

/// Pure cross-platform headless predicate used by both `native_notify` and `native_menu`:
/// - Any OS: truthy `YMIR_HEADLESS`, `YMIR_HEADLESS_REAL`, or `CI`.
/// - Linux: additionally headless when both `DISPLAY` and `WAYLAND_DISPLAY` are absent/empty.
pub fn is_headless_from_env(os_tag: std.Target.Os.Tag, env: HeadlessEnv) bool {
    if (is_truthy_env(env.ymir_headless)) return true;
    if (is_truthy_env(env.ymir_headless_real)) return true;
    if (is_truthy_env(env.ci)) return true;
    if (os_tag == .linux) {
        if (!has_nonempty_env(env.display) and !has_nonempty_env(env.wayland_display)) {
            return true;
        }
    }
    return false;
}

fn read_posix_env(name: [*:0]const u8) ?[]const u8 {
    if (comptime builtin.os.tag == .windows) return null;
    const raw = std.c.getenv(name) orelse return null;
    return std.mem.span(raw);
}

const Win32Env = if (builtin.os.tag == .windows) struct {
    extern "kernel32" fn GetEnvironmentVariableA(
        lpName: [*:0]const u8,
        lpBuffer: [*]u8,
        nSize: u32,
    ) callconv(.winapi) u32;

    fn read(name: [*:0]const u8, buf: []u8) ?[]const u8 {
        const len = GetEnvironmentVariableA(name, buf.ptr, @intCast(buf.len));
        if (len == 0) return null;
        if (len >= buf.len) return "1";
        return buf[0..len];
    }
} else struct {
    fn read(_: [*:0]const u8, _: []u8) ?[]const u8 {
        return null;
    }
};

/// Returns true when the process environment marks a headless session (`YMIR_HEADLESS`,
/// `YMIR_HEADLESS_REAL`, `CI`, or missing `DISPLAY`/`WAYLAND_DISPLAY` on Linux).
pub fn env_is_headless() bool {
    if (comptime builtin.os.tag == .windows) {
        var b1: [64]u8 = undefined;
        var b2: [64]u8 = undefined;
        var b3: [64]u8 = undefined;
        return is_headless_from_env(.windows, .{
            .ymir_headless = Win32Env.read("YMIR_HEADLESS", &b1),
            .ymir_headless_real = Win32Env.read("YMIR_HEADLESS_REAL", &b2),
            .ci = Win32Env.read("CI", &b3),
        });
    }
    return is_headless_from_env(builtin.os.tag, .{
        .ymir_headless = read_posix_env("YMIR_HEADLESS"),
        .ymir_headless_real = read_posix_env("YMIR_HEADLESS_REAL"),
        .ci = read_posix_env("CI"),
        .display = read_posix_env("DISPLAY"),
        .wayland_display = read_posix_env("WAYLAND_DISPLAY"),
    });
}

/// Maps `titan.overlays.NativeNotice.Urgency` onto a freedesktop D-Bus urgency hint byte (`0..2`).
/// `.high` maps to normal (`1`) with an extended timeout while `.critical` maps to critical (`2`).
pub fn dbus_urgency_byte(urgency: Urgency) u8 {
    return switch (urgency) {
        .normal => DBUS_URGENCY_NORMAL,
        .high => DBUS_URGENCY_NORMAL,
        .critical => DBUS_URGENCY_CRITICAL,
    };
}

/// Maps `NativeNotice.Urgency` onto freedesktop `expire_timeout` milliseconds.
pub fn dbus_expire_timeout_ms(urgency: Urgency) i32 {
    return switch (urgency) {
        .normal => -1,
        .high => 8000,
        .critical => 0,
    };
}

/// Maps `NativeNotice.Urgency` and `Severity` onto Win32 `NOTIFYICONDATAW.dwInfoFlags`.
pub fn win32_info_flags(urgency: Urgency, severity: Severity) u32 {
    const icon_flag: u32 = switch (severity) {
        .info, .success => WIN32_NIIF_INFO,
        .warning => WIN32_NIIF_WARNING,
        .danger => WIN32_NIIF_ERROR,
    };
    return switch (urgency) {
        .normal => icon_flag | WIN32_NIIF_NOSOUND,
        .high, .critical => icon_flag,
    };
}

/// Encodes UTF-8 `src` into a bounded NUL-terminated UTF-16LE buffer `dst` with zero overflows.
/// Never splits a UTF-16 surrogate pair across the end of `dst` and skips embedded NUL bytes.
pub fn encode_utf16_bounded(src: []const u8, dst: []u16) usize {
    if (dst.len == 0) return 0;
    const limit = dst.len - 1;
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_len < limit) {
        const seq_len = std.unicode.utf8ByteSequenceLength(src[i]) catch {
            dst[out_len] = 0xFFFD;
            out_len += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > src.len) {
            dst[out_len] = 0xFFFD;
            out_len += 1;
            break;
        }
        const cp = std.unicode.utf8Decode(src[i .. i + seq_len]) catch {
            dst[out_len] = 0xFFFD;
            out_len += 1;
            i += 1;
            continue;
        };
        i += seq_len;
        if (cp == 0) continue;
        if (cp <= 0xFFFF) {
            dst[out_len] = @intCast(cp);
            out_len += 1;
        } else {
            if (out_len + 2 > limit) break;
            const adjusted = cp - 0x10000;
            dst[out_len] = @intCast(0xD800 + (adjusted >> 10));
            dst[out_len + 1] = @intCast(0xDC00 + (adjusted & 0x3FF));
            out_len += 2;
        }
    }
    dst[out_len] = 0;
    return out_len;
}

/// Truncates `src` into `dst` without splitting a multi-byte UTF-8 codepoint, removing NUL bytes
/// and replacing malformed UTF-8 sequences with `'?'` so `libdbus` never aborts.
pub fn truncate_utf8_safe(src: []const u8, dst: []u8) usize {
    if (dst.len == 0) return 0;
    var out_len: usize = 0;
    var i: usize = 0;
    while (i < src.len and out_len < dst.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(src[i]) catch {
            if (out_len + 1 > dst.len) break;
            dst[out_len] = '?';
            out_len += 1;
            i += 1;
            continue;
        };
        if (i + seq_len > src.len) break;
        const cp = std.unicode.utf8Decode(src[i .. i + seq_len]) catch {
            if (out_len + 1 > dst.len) break;
            dst[out_len] = '?';
            out_len += 1;
            i += 1;
            continue;
        };
        if (cp == 0) {
            i += seq_len;
            continue;
        }
        if (out_len + seq_len > dst.len) break;
        @memcpy(dst[out_len .. out_len + seq_len], src[i .. i + seq_len]);
        out_len += seq_len;
        i += seq_len;
    }
    return out_len;
}

/// Builds a normalized macOS notification payload from a `NativeNotice` and optional `tag`.
pub fn build_macos_payload(notice: NativeNotice, tag: []const u8) MacosPayload {
    return .{
        .title = notice.title,
        .body = notice.body,
        .tag = tag,
        .play_default_sound = notice.urgency != .normal,
    };
}

/// Builds a bounded Win32 `NOTIFYICONDATAW` payload from a `NativeNotice`.
pub fn build_win32_notify_data(
    notice: NativeNotice,
    hwnd: ?*anyopaque,
    uid: u32,
) NotifyIconDataW {
    var data: NotifyIconDataW = .{
        .cb_size = @sizeOf(NotifyIconDataW),
        .hwnd = hwnd,
        .uid = uid,
        .uflags = WIN32_NIF_INFO | WIN32_NIF_TIP,
        .dw_info_flags = win32_info_flags(notice.urgency, notice.severity),
    };
    _ = encode_utf16_bounded("Ymir", &data.sz_tip);
    _ = encode_utf16_bounded(notice.title, &data.sz_info_title);
    _ = encode_utf16_bounded(notice.body, &data.sz_info);
    return data;
}

/// Builds a UTF-8-safe, NUL-terminated D-Bus notification payload from a `NativeNotice`.
pub fn build_dbus_payload(notice: NativeNotice, tag: []const u8) DbusPayload {
    var payload: DbusPayload = .{
        // Per freedesktop.org Notifications spec, 0 requests a fresh server-assigned ID;
        // never send an app-local NoticeId because server IDs are global across all clients.
        .replaces_id = 0,
        .urgency_byte = dbus_urgency_byte(notice.urgency),
        .expire_timeout_ms = dbus_expire_timeout_ms(notice.urgency),
    };
    payload.summary_len = truncate_utf8_safe(
        notice.title,
        payload.summary_buf[0..DBUS_SUMMARY_BYTES_MAX],
    );
    payload.summary_buf[payload.summary_len] = 0;

    payload.body_len = truncate_utf8_safe(
        notice.body,
        payload.body_buf[0..DBUS_BODY_BYTES_MAX],
    );
    payload.body_buf[payload.body_len] = 0;

    payload.tag_len = truncate_utf8_safe(
        tag,
        payload.tag_buf[0..DBUS_TAG_BYTES_MAX],
    );
    payload.tag_buf[payload.tag_len] = 0;
    return payload;
}

/// Formats a `DbusPayload` into a deterministic diagnostic string for tests and logging.
pub fn format_dbus_payload(
    allocator: Allocator,
    payload: *const DbusPayload,
) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.print(
        "app={s} replaces={d} urgency={d} timeout={d} summary=\"{s}\" body=\"{s}\" tag=\"{s}\"",
        .{
            payload.app_name,
            payload.replaces_id,
            payload.urgency_byte,
            payload.expire_timeout_ms,
            payload.summary(),
            payload.body(),
            payload.tag(),
        },
    ) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Runtime platform notification bridge holding OS handle state and headless guards.
pub const Bridge = struct {
    backend: Backend,
    headless: bool = false,
    window_handle: ?*anyopaque = null,
    win32_icon_uid: u32 = 1,
    win32_icon_added: bool = false,
    dispatched_count: u64 = 0,
    suppressed_count: u64 = 0,

    pub fn init(backend: Backend, headless: bool) Bridge {
        return .{
            .backend = backend,
            .headless = headless or env_is_headless(),
        };
    }

    pub fn deinit(bridge: *Bridge) void {
        if (comptime builtin.os.tag == .windows) {
            if (bridge.win32_icon_added and !bridge.headless) {
                var data: NotifyIconDataW = .{
                    .cb_size = @sizeOf(NotifyIconDataW),
                    .hwnd = bridge.window_handle,
                    .uid = bridge.win32_icon_uid,
                };
                _ = Win32.shell_notify_icon_w(WIN32_NIM_DELETE, &data);
                bridge.win32_icon_added = false;
            }
        }
    }

    /// Lightweight notification request for callers without a queued `NativeNotice`.
    pub const SendRequest = struct {
        title: []const u8,
        body: []const u8 = "",
        tag: []const u8 = "",
        severity: Severity = .info,
        urgency: Urgency = .normal,
        action: []const u8 = "",
    };

    /// Dispatches a `SendRequest` through the active platform backend (or headless guard).
    pub fn send(bridge: *Bridge, req: SendRequest) DispatchResult {
        return bridge.dispatch_with_tag(.{
            .id = @fromBackingInt(@intCast(0)),
            .severity = req.severity,
            .urgency = req.urgency,
            .title = req.title,
            .body = req.body,
            .action = req.action,
        }, req.tag);
    }

    /// Dispatches a `titan.overlays.NativeNotice` with an empty tag.
    pub fn dispatch(bridge: *Bridge, notice: NativeNotice) DispatchResult {
        return bridge.dispatch_with_tag(notice, "");
    }
    /// Dispatches a `titan.overlays.NativeNotice` with an optional deduplication `tag`.
    pub fn dispatch_with_tag(
        bridge: *Bridge,
        notice: NativeNotice,
        tag: []const u8,
    ) DispatchResult {
        const replaces_id: u32 = 0;
        if (bridge.backend == .noop) {
            return .{
                .backend = .noop,
                .status = .noop,
                .urgency = notice.urgency,
                .replaces_id = replaces_id,
            };
        }
        if (bridge.headless or env_is_headless()) {
            bridge.suppressed_count += 1;
            return .{
                .backend = bridge.backend,
                .status = .suppressed_headless,
                .urgency = notice.urgency,
                .replaces_id = replaces_id,
            };
        }

        const status: DispatchStatus = switch (bridge.backend) {
            .macos_user_notification => bridge.dispatch_macos(notice, tag),
            .windows_shell_notify => bridge.dispatch_win32(notice),
            .linux_dbus_notify => bridge.dispatch_linux(notice, tag),
            .noop => .noop,
        };
        if (status == .dispatched) {
            bridge.dispatched_count += 1;
        } else if (status == .suppressed_headless) {
            bridge.suppressed_count += 1;
        }
        return .{
            .backend = bridge.backend,
            .status = status,
            .urgency = notice.urgency,
            .replaces_id = replaces_id,
        };
    }

    fn dispatch_macos(bridge: *Bridge, notice: NativeNotice, tag: []const u8) DispatchStatus {
        _ = bridge;
        if (comptime builtin.os.tag != .macos) return .noop;
        const payload = build_macos_payload(notice, tag);
        return MacosObjc.deliver(payload);
    }

    fn dispatch_win32(bridge: *Bridge, notice: NativeNotice) DispatchStatus {
        if (comptime builtin.os.tag != .windows) return .noop;
        var data = build_win32_notify_data(notice, bridge.window_handle, bridge.win32_icon_uid);
        const msg: u32 = if (bridge.win32_icon_added) WIN32_NIM_MODIFY else WIN32_NIM_ADD;
        const ok = Win32.shell_notify_icon_w(msg, &data);
        if (ok != 0) {
            bridge.win32_icon_added = true;
            return .dispatched;
        }
        return .fallback_unavailable;
    }

    fn dispatch_linux(bridge: *Bridge, notice: NativeNotice, tag: []const u8) DispatchStatus {
        _ = bridge;
        if (comptime builtin.os.tag != .linux) return .noop;
        const payload = build_dbus_payload(notice, tag);
        return if (LinuxDbus.send_notify(&payload)) .dispatched else .fallback_unavailable;
    }
};

const MacosObjc = if (builtin.os.tag == .macos) struct {
    extern "c" fn objc_getClass(name: [*:0]const u8) ?*anyopaque;
    extern "c" fn sel_registerName(name: [*:0]const u8) *anyopaque;
    extern "c" fn objc_msgSend() void;

    fn send_obj(target: *anyopaque, sel: [*:0]const u8) ?*anyopaque {
        const f: *const fn (*anyopaque, *anyopaque) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        return f(target, sel_registerName(sel));
    }

    fn send_set_obj(target: *anyopaque, sel: [*:0]const u8, arg: ?*anyopaque) void {
        const f: *const fn (*anyopaque, *anyopaque, ?*anyopaque) callconv(.c) void =
            @ptrCast(&objc_msgSend);
        f(target, sel_registerName(sel), arg);
    }

    fn responds_to(target: *anyopaque, sel: [*:0]const u8) bool {
        const f: *const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.c) bool =
            @ptrCast(&objc_msgSend);
        return f(target, sel_registerName("respondsToSelector:"), sel_registerName(sel));
    }

    fn release(obj: *anyopaque) void {
        const f: *const fn (*anyopaque, *anyopaque) callconv(.c) void = @ptrCast(&objc_msgSend);
        f(obj, sel_registerName("release"));
    }

    fn ns_string(text: []const u8) ?*anyopaque {
        const cls = objc_getClass("NSString") orelse return null;
        const alloc_obj = send_obj(cls, "alloc") orelse return null;
        const init_fn: *const fn (
            *anyopaque,
            *anyopaque,
            [*]const u8,
            usize,
            usize,
        ) callconv(.c) ?*anyopaque = @ptrCast(&objc_msgSend);
        return init_fn(
            alloc_obj,
            sel_registerName("initWithBytes:length:encoding:"),
            text.ptr,
            text.len,
            4,
        );
    }

    fn has_bundle_identifier() bool {
        const bundle_cls = objc_getClass("NSBundle") orelse return false;
        const main_bundle = send_obj(bundle_cls, "mainBundle") orelse return false;
        return send_obj(main_bundle, "bundleIdentifier") != null;
    }

    fn deliver(payload: MacosPayload) DispatchStatus {
        // Without an app bundle identifier (CLI / headless / test runner), AppKit notification
        // centers throw or silently fail; treat as headless suppression.
        if (!has_bundle_identifier()) return .suppressed_headless;

        const center_cls = objc_getClass("NSUserNotificationCenter") orelse
            return .fallback_unavailable;
        const center = send_obj(center_cls, "defaultUserNotificationCenter") orelse
            return .fallback_unavailable;
        if (!responds_to(center, "deliverNotification:")) return .fallback_unavailable;

        const notif_cls = objc_getClass("NSUserNotification") orelse return .fallback_unavailable;
        const alloc_obj = send_obj(notif_cls, "alloc") orelse return .fallback_unavailable;
        const notif = send_obj(alloc_obj, "init") orelse return .fallback_unavailable;
        defer release(notif);

        if (ns_string(payload.title)) |ns_title| {
            defer release(ns_title);
            send_set_obj(notif, "setTitle:", ns_title);
        }
        if (ns_string(payload.body)) |ns_body| {
            defer release(ns_body);
            send_set_obj(notif, "setInformativeText:", ns_body);
        }
        if (payload.tag.len > 0) {
            if (ns_string(payload.tag)) |ns_tag| {
                defer release(ns_tag);
                if (responds_to(notif, "setIdentifier:")) {
                    send_set_obj(notif, "setIdentifier:", ns_tag);
                }
            }
        }
        if (payload.play_default_sound) {
            if (ns_string("NSUserNotificationDefaultSoundName")) |ns_sound| {
                defer release(ns_sound);
                send_set_obj(notif, "setSoundName:", ns_sound);
            }
        }
        send_set_obj(center, "deliverNotification:", notif);
        return .dispatched;
    }
} else struct {
    fn deliver(_: MacosPayload) DispatchStatus {
        return .noop;
    }
};

const Win32 = struct {
    const WINAPI: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;

    const Api = if (builtin.os.tag == .windows) struct {
        extern "shell32" fn Shell_NotifyIconW(
            dwMessage: u32,
            lpData: *const NotifyIconDataW,
        ) callconv(WINAPI) i32;

        fn shell_notify_icon_w(dw_message: u32, lp_data: *const NotifyIconDataW) i32 {
            return Shell_NotifyIconW(dw_message, lp_data);
        }
    } else struct {
        fn shell_notify_icon_w(_: u32, _: *const NotifyIconDataW) i32 {
            return 0;
        }
    };

    fn shell_notify_icon_w(dw_message: u32, lp_data: *const NotifyIconDataW) i32 {
        return Api.shell_notify_icon_w(dw_message, lp_data);
    }
};

const LinuxDbus = if (builtin.os.tag == .linux) struct {
    const Connection = opaque {};
    const Message = opaque {};

    const ErrorStruct = extern struct {
        name: ?[*:0]const u8 = null,
        message: ?[*:0]const u8 = null,
        flags: c_uint = 0,
        padding: ?*anyopaque = null,
    };

    const Iter = extern struct {
        storage: [12]u64 = @splat(0),
    };

    const BUS_SESSION: c_int = 0;
    const TYPE_BYTE: c_int = 'y';
    const TYPE_INT32: c_int = 'i';
    const TYPE_UINT32: c_int = 'u';
    const TYPE_STRING: c_int = 's';
    const TYPE_VARIANT: c_int = 'v';
    const TYPE_ARRAY: c_int = 'a';
    const TYPE_DICT_ENTRY: c_int = 'e';

    const Lib = struct {
        error_init: *const fn (*ErrorStruct) callconv(.c) void,
        error_free: *const fn (*ErrorStruct) callconv(.c) void,
        bus_get_private: *const fn (c_int, *ErrorStruct) callconv(.c) ?*Connection,
        connection_set_exit_on_disconnect: *const fn (*Connection, u32) callconv(.c) void,
        connection_send: *const fn (*Connection, *Message, ?*u32) callconv(.c) u32,
        connection_flush: *const fn (*Connection) callconv(.c) void,
        connection_close: *const fn (*Connection) callconv(.c) void,
        connection_unref: *const fn (*Connection) callconv(.c) void,
        message_new_method_call: *const fn (
            ?[*:0]const u8,
            [*:0]const u8,
            ?[*:0]const u8,
            [*:0]const u8,
        ) callconv(.c) ?*Message,
        message_unref: *const fn (*Message) callconv(.c) void,
        message_iter_init_append: *const fn (*Message, *Iter) callconv(.c) void,
        message_iter_append_basic: *const fn (*Iter, c_int, *const anyopaque) callconv(.c) u32,
        message_iter_open_container: *const fn (
            *Iter,
            c_int,
            ?[*:0]const u8,
            *Iter,
        ) callconv(.c) u32,
        message_iter_close_container: *const fn (*Iter, *Iter) callconv(.c) u32,
    };

    const LoadState = enum(u8) { unloaded, missing, ready };
    var load_state: LoadState = .unloaded;
    var lib: Lib = undefined;

    fn load_lib() ?*const Lib {
        switch (load_state) {
            .ready => return &lib,
            .missing => return null,
            .unloaded => {},
        }
        load_state = .missing;
        var dyn = std.DynLib.open("libdbus-1.so.3") catch |err| {
            log.debug("libdbus-1.so.3 unavailable: {t}; desktop notifications off", .{err});
            return null;
        };
        inline for (@typeInfo(Lib).@"struct".field_names) |field| {
            const symbol: [:0]const u8 = "dbus_" ++ field;
            @field(lib, field) = dyn.lookup(@FieldType(Lib, field), symbol) orelse {
                dyn.close();
                return null;
            };
        }
        load_state = .ready;
        return &lib;
    }

    fn send_notify(payload: *const DbusPayload) bool {
        const l = load_lib() orelse return false;
        var err: ErrorStruct = .{};
        l.error_init(&err);
        defer l.error_free(&err);

        const conn = l.bus_get_private(BUS_SESSION, &err) orelse return false;
        l.connection_set_exit_on_disconnect(conn, 0);
        defer {
            l.connection_close(conn);
            l.connection_unref(conn);
        }

        const msg = l.message_new_method_call(
            "org.freedesktop.Notifications",
            "/org/freedesktop/Notifications",
            "org.freedesktop.Notifications",
            "Notify",
        ) orelse return false;
        defer l.message_unref(msg);

        var iter: Iter = .{};
        l.message_iter_init_append(msg, &iter);

        var app_name_ptr: [*:0]const u8 = payload.app_name.ptr;
        var replaces_id: u32 = payload.replaces_id;
        var app_icon_ptr: [*:0]const u8 = payload.app_icon.ptr;
        var summary_ptr: [*:0]const u8 = payload.summary().ptr;
        var body_ptr: [*:0]const u8 = payload.body().ptr;
        var timeout_ms: i32 = payload.expire_timeout_ms;

        if (l.message_iter_append_basic(&iter, TYPE_STRING, @ptrCast(&app_name_ptr)) == 0) {
            return false;
        }
        if (l.message_iter_append_basic(&iter, TYPE_UINT32, @ptrCast(&replaces_id)) == 0) {
            return false;
        }
        if (l.message_iter_append_basic(&iter, TYPE_STRING, @ptrCast(&app_icon_ptr)) == 0) {
            return false;
        }
        if (l.message_iter_append_basic(&iter, TYPE_STRING, @ptrCast(&summary_ptr)) == 0) {
            return false;
        }
        if (l.message_iter_append_basic(&iter, TYPE_STRING, @ptrCast(&body_ptr)) == 0) {
            return false;
        }

        // actions: as (empty array)
        var actions_iter: Iter = .{};
        if (l.message_iter_open_container(&iter, TYPE_ARRAY, "s", &actions_iter) == 0) {
            return false;
        }
        if (l.message_iter_close_container(&iter, &actions_iter) == 0) return false;

        // hints: a{sv} containing urgency byte (and optional x-ymir-tag string)
        var hints_iter: Iter = .{};
        if (l.message_iter_open_container(&iter, TYPE_ARRAY, "{sv}", &hints_iter) == 0) {
            return false;
        }
        if (!append_hint_byte(l, &hints_iter, "urgency", payload.urgency_byte)) return false;
        if (payload.tag_len > 0) {
            if (!append_hint_string(l, &hints_iter, "x-ymir-tag", payload.tag().ptr)) {
                return false;
            }
        }
        if (l.message_iter_close_container(&iter, &hints_iter) == 0) return false;

        if (l.message_iter_append_basic(&iter, TYPE_INT32, @ptrCast(&timeout_ms)) == 0) {
            return false;
        }

        // Fire-and-forget send + flush so the GUI thread never blocks on the daemon.
        var serial: u32 = 0;
        if (l.connection_send(conn, msg, &serial) == 0) return false;
        l.connection_flush(conn);
        return true;
    }

    fn append_hint_byte(l: *const Lib, hints_iter: *Iter, key: [*:0]const u8, value: u8) bool {
        var entry: Iter = .{};
        if (l.message_iter_open_container(hints_iter, TYPE_DICT_ENTRY, null, &entry) == 0) {
            return false;
        }
        var key_ptr = key;
        if (l.message_iter_append_basic(&entry, TYPE_STRING, @ptrCast(&key_ptr)) == 0) {
            return false;
        }
        var variant: Iter = .{};
        if (l.message_iter_open_container(&entry, TYPE_VARIANT, "y", &variant) == 0) {
            return false;
        }
        var byte_val = value;
        if (l.message_iter_append_basic(&variant, TYPE_BYTE, @ptrCast(&byte_val)) == 0) {
            return false;
        }
        if (l.message_iter_close_container(&entry, &variant) == 0) return false;
        return l.message_iter_close_container(hints_iter, &entry) != 0;
    }

    fn append_hint_string(
        l: *const Lib,
        hints_iter: *Iter,
        key: [*:0]const u8,
        value: [*:0]const u8,
    ) bool {
        var entry: Iter = .{};
        if (l.message_iter_open_container(hints_iter, TYPE_DICT_ENTRY, null, &entry) == 0) {
            return false;
        }
        var key_ptr = key;
        if (l.message_iter_append_basic(&entry, TYPE_STRING, @ptrCast(&key_ptr)) == 0) {
            return false;
        }
        var variant: Iter = .{};
        if (l.message_iter_open_container(&entry, TYPE_VARIANT, "s", &variant) == 0) {
            return false;
        }
        var val_ptr = value;
        if (l.message_iter_append_basic(&variant, TYPE_STRING, @ptrCast(&val_ptr)) == 0) {
            return false;
        }
        if (l.message_iter_close_container(&entry, &variant) == 0) return false;
        return l.message_iter_close_container(hints_iter, &entry) != 0;
    }
} else struct {
    fn send_notify(_: *const DbusPayload) bool {
        return false;
    }
};

// ---------------------------------------------------------------------------
// Tests (runnable on macOS and every host via `zig build gui_test -Dui=gui`)
// ---------------------------------------------------------------------------

test "native_notify: Backend.native matches host OS" {
    const expected: Backend = switch (builtin.os.tag) {
        .macos => .macos_user_notification,
        .windows => .windows_shell_notify,
        .linux => .linux_dbus_notify,
        else => .noop,
    };
    try std.testing.expectEqual(expected, Backend.native());
}

test "native_notify: Win32 NOTIFYICONDATAW UTF-16 bounded conversion and zero overflow" {
    const pad_a: [80]u8 = @splat('A');
    const pad_b: [300]u8 = @splat('B');
    const long_title = "Build Completed: " ++ pad_a;
    const long_body = "Finished target x86_64-windows " ++ pad_b;
    const notice: NativeNotice = .{
        .id = @fromBackingInt(@intCast(7)),
        .severity = .warning,
        .urgency = .high,
        .title = long_title,
        .body = long_body,
        .action = "Open",
    };

    const data = build_win32_notify_data(notice, null, 42);
    try std.testing.expectEqual(@as(u32, @sizeOf(NotifyIconDataW)), data.cb_size);
    try std.testing.expectEqual(@as(u32, 42), data.uid);
    try std.testing.expectEqual(WIN32_NIIF_WARNING, data.dw_info_flags);
    try std.testing.expectEqual(@as(u16, 0), data.sz_info_title[WIN32_TITLE_UNITS_MAX - 1]);
    try std.testing.expectEqual(@as(u16, 0), data.sz_info[WIN32_INFO_UNITS_MAX - 1]);
    try std.testing.expectEqual(@as(u16, 'B'), data.sz_info_title[0]);

    // Surrogate pair (U+1F514 bell) must never split across a tight UTF-16 destination.
    var tight: [3]u16 = undefined;
    const written = encode_utf16_bounded("!\xf0\x9f\x94\x94", &tight);
    try std.testing.expectEqual(@as(usize, 1), written);
    try std.testing.expectEqual(@as(u16, '!'), tight[0]);
    try std.testing.expectEqual(@as(u16, 0), tight[1]);

    // When room exists, surrogate pair encodes cleanly into 2 UTF-16 units + NUL.
    var roomy: [4]u16 = undefined;
    const roomy_n = encode_utf16_bounded("!\xf0\x9f\x94\x94", &roomy);
    try std.testing.expectEqual(@as(usize, 3), roomy_n);
    try std.testing.expectEqual(@as(u16, 0xD83D), roomy[1]);
    try std.testing.expectEqual(@as(u16, 0xDD14), roomy[2]);
    try std.testing.expectEqual(@as(u16, 0), roomy[3]);
}

test "native_notify: D-Bus urgency, UTF-8 truncation, and payload formatting" {
    const alloc = std.testing.allocator;

    try std.testing.expectEqual(DBUS_URGENCY_NORMAL, dbus_urgency_byte(.normal));
    try std.testing.expectEqual(DBUS_URGENCY_NORMAL, dbus_urgency_byte(.high));
    try std.testing.expectEqual(DBUS_URGENCY_CRITICAL, dbus_urgency_byte(.critical));
    try std.testing.expectEqual(@as(i32, -1), dbus_expire_timeout_ms(.normal));
    try std.testing.expectEqual(@as(i32, 8000), dbus_expire_timeout_ms(.high));
    try std.testing.expectEqual(@as(i32, 0), dbus_expire_timeout_ms(.critical));

    // UTF-8 multi-byte character (3-byte euro sign) must not be truncated mid-sequence.
    var trunc_buf: [4]u8 = undefined;
    const trunc_len = truncate_utf8_safe("ab\xe2\x82\xac", &trunc_buf);
    try std.testing.expectEqual(@as(usize, 2), trunc_len);
    try std.testing.expectEqualStrings("ab", trunc_buf[0..trunc_len]);
    try std.testing.expect(std.unicode.utf8ValidateSlice(trunc_buf[0..trunc_len]));

    var queue: NotificationQueue = .{};
    const pushed = try queue.push(1000, .{
        .severity = .danger,
        .title = "Build Failed",
        .body = "Undefined symbol\x00 in gui\xff",
        .action = "Inspect",
    }, null);
    const notice_ptr = queue.find(pushed.id) orelse return error.TestUnexpectedResult;
    const native_notice = notice_ptr.native();

    const payload = build_dbus_payload(native_notice, "build-alert");
    try std.testing.expectEqual(DBUS_URGENCY_CRITICAL, payload.urgency_byte);
    try std.testing.expectEqual(@as(i32, 0), payload.expire_timeout_ms);
    try std.testing.expectEqualStrings("Build Failed", payload.summary());
    try std.testing.expectEqualStrings("Undefined symbol in gui?", payload.body());
    try std.testing.expectEqualStrings("build-alert", payload.tag());

    const formatted = try format_dbus_payload(alloc, &payload);
    defer alloc.free(formatted);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "urgency=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "timeout=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, formatted, "tag=\"build-alert\"") != null);
}

test "native_notify: headless suppression and all Backend enum branches" {
    const notice: NativeNotice = .{
        .id = @fromBackingInt(@intCast(3)),
        .severity = .info,
        .urgency = .normal,
        .title = "Ready",
        .body = "Session connected",
        .action = "",
    };

    inline for (.{
        Backend.macos_user_notification,
        Backend.windows_shell_notify,
        Backend.linux_dbus_notify,
        Backend.noop,
    }) |backend| {
        var bridge = Bridge.init(backend, true);
        defer bridge.deinit();
        const res = bridge.dispatch_with_tag(notice, "session-ready");
        try std.testing.expectEqual(backend, res.backend);
        try std.testing.expectEqual(Urgency.normal, res.urgency);
        try std.testing.expectEqual(@as(u32, 0), res.replaces_id);
        if (backend == .noop) {
            try std.testing.expectEqual(DispatchStatus.noop, res.status);
            try std.testing.expectEqual(@as(u64, 0), bridge.suppressed_count);
        } else {
            try std.testing.expectEqual(DispatchStatus.suppressed_headless, res.status);
            try std.testing.expectEqual(@as(u64, 1), bridge.suppressed_count);
        }
        try std.testing.expectEqual(@as(u64, 0), bridge.dispatched_count);
    }

    // Normal severity info notice on Windows suppresses balloon sound.
    try std.testing.expectEqual(
        WIN32_NIIF_INFO | WIN32_NIIF_NOSOUND,
        win32_info_flags(.normal, .info),
    );
    try std.testing.expectEqual(
        WIN32_NIIF_ERROR,
        win32_info_flags(.critical, .danger),
    );

    const mac_payload = build_macos_payload(notice, "session-ready");
    try std.testing.expectEqualStrings("Ready", mac_payload.title);
    try std.testing.expectEqualStrings("session-ready", mac_payload.tag);
    try std.testing.expect(!mac_payload.play_default_sound);
}
test "native_notify: is_headless_from_env covers YMIR_HEADLESS, CI, and Linux display vars" {
    try std.testing.expect(!is_headless_from_env(.macos, .{}));
    try std.testing.expect(!is_headless_from_env(.windows, .{}));
    try std.testing.expect(is_headless_from_env(.macos, .{ .ymir_headless = "1" }));
    try std.testing.expect(is_headless_from_env(.windows, .{ .ymir_headless = "1" }));
    try std.testing.expect(is_headless_from_env(.macos, .{ .ymir_headless_real = "1" }));
    try std.testing.expect(is_headless_from_env(.windows, .{ .ci = "true" }));
    try std.testing.expect(!is_headless_from_env(.macos, .{ .ymir_headless = "0", .ci = "false" }));

    // Linux is headless unless DISPLAY or WAYLAND_DISPLAY is non-empty.
    try std.testing.expect(is_headless_from_env(.linux, .{}));
    try std.testing.expect(is_headless_from_env(.linux, .{ .display = "", .wayland_display = "" }));
    try std.testing.expect(!is_headless_from_env(.linux, .{ .display = ":0" }));
    try std.testing.expect(!is_headless_from_env(.linux, .{ .wayland_display = "wayland-0" }));
    try std.testing.expect(is_headless_from_env(.linux, .{ .display = ":0", .ci = "1" }));
}

test "native_notify: Bridge.send lifecycle in headless mode" {
    var bridge = Bridge.init(Backend.native(), true);
    defer bridge.deinit();

    const r1 = bridge.send(.{
        .title = "Turn complete",
        .body = "Finished editing files",
        .tag = "turn-complete",
        .urgency = .high,
    });
    const r2 = bridge.send(.{
        .title = "Build warning",
        .body = "Unused variable",
        .severity = .warning,
    });

    if (Backend.native() == .noop) {
        try std.testing.expectEqual(DispatchStatus.noop, r1.status);
        try std.testing.expectEqual(DispatchStatus.noop, r2.status);
        try std.testing.expectEqual(@as(u64, 0), bridge.suppressed_count);
    } else {
        try std.testing.expectEqual(DispatchStatus.suppressed_headless, r1.status);
        try std.testing.expectEqual(DispatchStatus.suppressed_headless, r2.status);
        try std.testing.expectEqual(@as(u64, 2), bridge.suppressed_count);
    }
    try std.testing.expectEqual(@as(u64, 0), bridge.dispatched_count);
    try std.testing.expectEqual(Urgency.high, r1.urgency);
    try std.testing.expectEqual(Urgency.normal, r2.urgency);
}
