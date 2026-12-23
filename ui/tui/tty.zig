//! The terminal device of the TUI: raw mode, the alternate screen, the size, the resize wake and
//! the restore of the terminal on every exit path: `close`, an error return, a panic and a
//! signal. One terminal per process: the restore state is global, so a signal handler and the
//! panic hook can reach it without allocation or locks.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;
const c = std.c;
const windows = std.os.windows;
const is_windows = builtin.os.tag == .windows;

/// The output buffer; a frame larger than this goes out in more than one write.
pub const OUTPUT_BYTES_MAX = 64 << 10;
/// The enter and the leave sequences fit in this.
const MODES_BYTES_MAX = 160;
/// CAN ends a sequence that a write cut in half, so the leave sequences parse.
const CANCEL = "\x18";
/// Partial writes per flush before the flush gives up.
const WRITES_MAX = 1024;
/// The handles a wait watches besides the terminal: one bit each in `Ready.handles`.
pub const HANDLES_MAX = 8;
/// How often Windows `wait` polls `GetConsoleScreenBufferInfo` during idle waits to catch
/// viewport-only resizes that do not emit `WINDOW_BUFFER_SIZE_EVENT`.
const WINDOWS_RESIZE_POLL_MS: u32 = 250;

pub const Options = struct {
    /// The device. `/dev/tty`, not stdin and stdout, so the TUI works when stdout is a pipe.
    /// Ignored on Windows, which attaches to the process console handles.
    path: [:0]const u8 = "/dev/tty",
    alternate_screen: bool = true,
    mouse: bool = true,
    focus: bool = true,
    /// Push the kitty keyboard mode (disambiguate) and query it.
    kitty_keyboard: bool = true,
};

pub const Error = error{
    AlreadyOpen,
    NotATerminal,
    TerminalLost,
    SetupFailed,
    ReadFailed,
    WriteFailed,
    WaitFailed,
    TooManyHandles,
};

/// The size of the screen; the pixel sizes are 0 when the terminal does not say them.
pub const CellSize = struct {
    columns: u16,
    rows: u16,
    width_px: u16 = 0,
    height_px: u16 = 0,
};

/// What woke `wait`.
pub const Ready = struct {
    input: bool = false,
    /// The terminal closed or reported hang-up/error without SIGHUP.
    hangup: bool = false,
    resize: bool = false,
    /// Bit i: handle i of the wait can be read.
    handles: u8 = 0,
};

/// Windows console control events delivered to `SetConsoleCtrlHandler`.
pub const ConsoleCtrlEvent = enum(u32) {
    ctrl_c = 0,
    ctrl_break = 1,
    ctrl_close = 2,
    ctrl_logoff = 5,
    ctrl_shutdown = 6,
};

/// Action to take on a Windows console control event.
pub const ConsoleCtrlAction = enum {
    ignore,
    ctrl_c,
    terminate,
};

/// True when a Windows console control event should restore the terminal and end the TUI loop.
pub fn handle_console_ctrl_event(ctrl_type: u32) bool {
    const kind = std.enums.fromInt(ConsoleCtrlEvent, ctrl_type) orelse return false;
    return switch (kind) {
        .ctrl_break, .ctrl_close, .ctrl_logoff, .ctrl_shutdown => true,
        .ctrl_c => false,
    };
}

/// Classify a Windows console control event given whether interrupts are ignored for a child.
pub fn classify_console_ctrl_event(
    ctrl_type: u32,
    ignore_interrupts_active: bool,
) ConsoleCtrlAction {
    const kind = std.enums.fromInt(ConsoleCtrlEvent, ctrl_type) orelse return .ignore;
    return switch (kind) {
        .ctrl_c => if (ignore_interrupts_active) .ignore else .ctrl_c,
        .ctrl_break, .ctrl_close, .ctrl_logoff, .ctrl_shutdown => .terminate,
    };
}

/// Win32 error codes that indicate the console handle or pipe was lost.
pub const WindowsErrorCode = enum(u32) {
    invalid_handle = 6,
    gen_failure = 31,
    broken_pipe = 109,
    no_data = 232,
    pipe_not_connected = 233,
};

/// True when a Win32 error code indicates the console or output pipe was lost.
pub fn is_windows_terminal_loss_error(code: u32) bool {
    const err = std.enums.fromInt(WindowsErrorCode, code) orelse return false;
    return switch (err) {
        .invalid_handle, .gen_failure, .broken_pipe, .no_data, .pipe_not_connected => true,
    };
}

/// Win32 `GetConsoleMode` / `SetConsoleMode` flags for standard input.
pub const ConsoleInputMode = struct {
    pub const PROCESSED_INPUT: u32 = 0x0001;
    pub const LINE_INPUT: u32 = 0x0002;
    pub const ECHO_INPUT: u32 = 0x0004;
    pub const WINDOW_INPUT: u32 = 0x0008;
    pub const MOUSE_INPUT: u32 = 0x0010;
    pub const INSERT_MODE: u32 = 0x0020;
    pub const QUICK_EDIT_MODE: u32 = 0x0040;
    pub const EXTENDED_FLAGS: u32 = 0x0080;
    pub const VIRTUAL_TERMINAL_INPUT: u32 = 0x0200;
};

/// Win32 `GetConsoleMode` / `SetConsoleMode` flags for standard output.
pub const ConsoleOutputMode = struct {
    pub const PROCESSED_OUTPUT: u32 = 0x0001;
    pub const WRAP_AT_EOL_OUTPUT: u32 = 0x0002;
    pub const VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;
    pub const DISABLE_NEWLINE_AUTO_RETURN: u32 = 0x0008;
};

/// Compute the Windows raw + VT input console mode from `original`.
pub fn make_windows_input_mode(original: u32, mouse: bool) u32 {
    const clear = ConsoleInputMode.PROCESSED_INPUT |
        ConsoleInputMode.LINE_INPUT |
        ConsoleInputMode.ECHO_INPUT |
        ConsoleInputMode.MOUSE_INPUT |
        ConsoleInputMode.INSERT_MODE;
    var mode = (original & ~clear) |
        ConsoleInputMode.WINDOW_INPUT |
        ConsoleInputMode.VIRTUAL_TERMINAL_INPUT;
    if (mouse) {
        mode = (mode & ~ConsoleInputMode.QUICK_EDIT_MODE) | ConsoleInputMode.EXTENDED_FLAGS;
    }
    return mode;
}

/// Compute the Windows VT output console mode from `original`.
pub fn make_windows_output_mode(original: u32) u32 {
    return original |
        ConsoleOutputMode.PROCESSED_OUTPUT |
        ConsoleOutputMode.VIRTUAL_TERMINAL_PROCESSING |
        ConsoleOutputMode.DISABLE_NEWLINE_AUTO_RETURN;
}

/// Win32 `COORD`.
pub const Coord = extern struct {
    x: i16,
    y: i16,
};

/// Win32 `SMALL_RECT`.
pub const SmallRect = extern struct {
    left: i16,
    top: i16,
    right: i16,
    bottom: i16,
};

/// Win32 `CONSOLE_SCREEN_BUFFER_INFO`.
pub const ConsoleScreenBufferInfo = extern struct {
    size: Coord,
    cursor_position: Coord,
    attributes: u16,
    window: SmallRect,
    maximum_window_size: Coord,
};

/// Visible viewport size in cells from `CONSOLE_SCREEN_BUFFER_INFO`.
pub fn cell_size_from_console_info(info: ConsoleScreenBufferInfo) CellSize {
    const win_cols = @as(i32, info.window.right) - @as(i32, info.window.left) + 1;
    const win_rows = @as(i32, info.window.bottom) - @as(i32, info.window.top) + 1;
    const cols: i32 = if (win_cols > 0) win_cols else @max(@as(i32, info.size.x), 0);
    const rows: i32 = if (win_rows > 0) win_rows else @max(@as(i32, info.size.y), 0);
    return .{
        .columns = @intCast(@min(cols, std.math.maxInt(u16))),
        .rows = @intCast(@min(rows, std.math.maxInt(u16))),
    };
}

/// Win32 `INPUT_RECORD.EventType`.
pub const InputEventType = enum(u16) {
    key = 0x0001,
    mouse = 0x0002,
    window_buffer_size = 0x0004,
    menu = 0x0008,
    focus = 0x0010,
};

/// Win32 `KEY_EVENT_RECORD.dwControlKeyState` bitmasks.
pub const ControlKeyState = struct {
    pub const RIGHT_ALT_PRESSED: u32 = 0x0001;
    pub const LEFT_ALT_PRESSED: u32 = 0x0002;
    pub const RIGHT_CTRL_PRESSED: u32 = 0x0004;
    pub const LEFT_CTRL_PRESSED: u32 = 0x0008;
    pub const SHIFT_PRESSED: u32 = 0x0010;
};

/// Win32 `KEY_EVENT_RECORD`.
pub const KeyEventRecord = extern struct {
    key_down: i32,
    repeat_count: u16,
    virtual_key_code: u16,
    virtual_scan_code: u16,
    unicode_char: u16,
    control_key_state: u32,
};

/// Win32 `WINDOW_BUFFER_SIZE_RECORD`.
pub const WindowBufferSizeRecord = extern struct {
    size: Coord,
};

/// Win32 `FOCUS_EVENT_RECORD`.
pub const FocusEventRecord = extern struct {
    set_focus: i32,
};

/// Win32 `INPUT_RECORD`.
pub const InputRecord = extern struct {
    event_type: u16,
    event: extern union {
        key: KeyEventRecord,
        window_buffer_size: WindowBufferSizeRecord,
        focus: FocusEventRecord,
        padding: [4]u32,
    },
};

comptime {
    assert(HANDLES_MAX <= @bitSizeOf(@FieldType(Ready, "handles")));
    assert(@sizeOf(Coord) == 4);
    assert(@sizeOf(SmallRect) == 8);
    assert(@sizeOf(ConsoleScreenBufferInfo) == 22);
    assert(@sizeOf(KeyEventRecord) == 16);
    assert(@offsetOf(KeyEventRecord, "unicode_char") == 10);
    assert(@offsetOf(KeyEventRecord, "control_key_state") == 12);
    assert(@sizeOf(InputRecord) == 20);
    assert(@offsetOf(InputRecord, "event") == 4);
}

/// Stateful decoder from Win32 `INPUT_RECORD` batches to UTF-8 VT bytes and resize flags.
pub const ConsoleInputDecoder = struct {
    pub const BUF_CAP = 512;
    const REPEATS_MAX = 64;
    const VK_SPACE: u16 = 0x20;
    const REPLACEMENT_UTF8 = "\xef\xbf\xbd";
    const CTRL_MASK: u32 = ControlKeyState.LEFT_CTRL_PRESSED | ControlKeyState.RIGHT_CTRL_PRESSED;
    const ALT_MASK: u32 = ControlKeyState.LEFT_ALT_PRESSED | ControlKeyState.RIGHT_ALT_PRESSED;

    buf: [BUF_CAP]u8 = undefined,
    head: u16 = 0,
    len: u16 = 0,
    high_surrogate: ?u16 = null,
    saw_resize: bool = false,

    pub fn available(d: *const ConsoleInputDecoder) usize {
        return d.len;
    }

    pub fn free_space(d: *const ConsoleInputDecoder) usize {
        return BUF_CAP - d.len;
    }

    pub fn push_byte(d: *ConsoleInputDecoder, byte: u8) void {
        if (d.len >= BUF_CAP) return;
        const idx = (@as(usize, d.head) + @as(usize, d.len)) % BUF_CAP;
        d.buf[idx] = byte;
        d.len += 1;
    }

    pub fn push_bytes(d: *ConsoleInputDecoder, bytes: []const u8) void {
        if (d.len + bytes.len > BUF_CAP) return;
        for (bytes) |byte| d.push_byte(byte);
    }

    pub fn drain(d: *ConsoleInputDecoder, out: []u8) usize {
        const count: usize = @min(out.len, @as(usize, d.len));
        for (0..count) |i| {
            const idx = (@as(usize, d.head) + i) % BUF_CAP;
            out[i] = d.buf[idx];
        }
        d.head = @intCast((@as(usize, d.head) + count) % BUF_CAP);
        d.len -= @intCast(count);
        return count;
    }

    pub fn take_resize(d: *ConsoleInputDecoder) bool {
        const hit = d.saw_resize;
        d.saw_resize = false;
        return hit;
    }

    pub fn feed_record(d: *ConsoleInputDecoder, record: InputRecord) void {
        const kind = std.enums.fromInt(InputEventType, record.event_type) orelse return;
        switch (kind) {
            .window_buffer_size => {
                d.saw_resize = true;
            },
            .key => d.feed_key(record.event.key),
            .mouse, .menu, .focus => {},
        }
    }

    fn feed_key(d: *ConsoleInputDecoder, key: KeyEventRecord) void {
        if (key.key_down == 0) return;
        const repeats: usize = @min(@max(@as(usize, key.repeat_count), 1), REPEATS_MAX);
        const unit = key.unicode_char;
        if (unit == 0) {
            const ctrl_down = (key.control_key_state & CTRL_MASK) != 0;
            const alt_down = (key.control_key_state & ALT_MASK) != 0;
            if (key.virtual_key_code == VK_SPACE and ctrl_down and !alt_down) {
                d.flush_dangling_surrogate();
                for (0..repeats) |_| d.push_byte(0x00);
            }
            return;
        }
        if (unit >= 0xd800 and unit <= 0xdbff) {
            d.flush_dangling_surrogate();
            d.high_surrogate = unit;
            return;
        }
        if (unit >= 0xdc00 and unit <= 0xdfff) {
            if (d.high_surrogate) |high| {
                d.high_surrogate = null;
                const cp = std.unicode.utf16DecodeSurrogatePair(&.{ high, unit }) catch 0xfffd;
                var utf8: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(cp, &utf8) catch unreachable;
                for (0..repeats) |_| d.push_bytes(utf8[0..n]);
                return;
            }
            for (0..repeats) |_| d.push_bytes(REPLACEMENT_UTF8);
            return;
        }
        d.flush_dangling_surrogate();
        var utf8: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(@as(u21, unit), &utf8) catch unreachable;
        for (0..repeats) |_| d.push_bytes(utf8[0..n]);
    }

    fn flush_dangling_surrogate(d: *ConsoleInputDecoder) void {
        if (d.high_surrogate != null) {
            d.high_surrogate = null;
            d.push_bytes(REPLACEMENT_UTF8);
        }
    }
};

/// True when a POSIX errno indicates the controlling terminal or output pipe was lost.
pub fn is_terminal_loss_errno(err: posix.E) bool {
    return switch (err) {
        .PIPE, .IO, .NXIO => true,
        else => false,
    };
}

/// The state the restore needs. Written before the signal handlers go in and read by them.
const Saved = if (is_windows) struct {
    in_handle: ?windows.HANDLE = null,
    out_handle: ?windows.HANDLE = null,
    wake_event: ?windows.HANDLE = null,
    original_in_mode: u32 = 0,
    raw_in_mode: u32 = 0,
    original_out_mode: u32 = 0,
    raw_out_mode: u32 = 0,
    original_in_cp: u32 = 0,
    original_out_cp: u32 = 0,
    enter: [MODES_BYTES_MAX]u8 = undefined,
    enter_len: u8 = 0,
    leave: [MODES_BYTES_MAX]u8 = undefined,
    leave_len: u8 = 0,
} else struct {
    fd: posix.fd_t = -1,
    wake_write: posix.fd_t = -1,
    original: posix.termios = undefined,
    raw: posix.termios = undefined,
    enter: [MODES_BYTES_MAX]u8 = undefined,
    enter_len: u8 = 0,
    leave: [MODES_BYTES_MAX]u8 = undefined,
    leave_len: u8 = 0,
};

var saved: Saved = .{};
/// True while the terminal is in raw mode on the alternate screen. The swap makes the restore
/// run once, also when a signal comes while `close` runs.
var entered: std.atomic.Value(bool) = .init(false);
var resized: std.atomic.Value(bool) = .init(false);
/// The continue handler ran since the last `stop_process`.
var continued: std.atomic.Value(bool) = .init(false);
/// Set when a console control event (such as Windows Ctrl+Break) requests clean shutdown.
var terminal_lost: std.atomic.Value(bool) = .init(false);
/// Pending Ctrl+C delivered via Windows `SetConsoleCtrlHandler` to inject as `0x03`.
var ctrl_c_pending: std.atomic.Value(bool) = .init(false);
/// True while an external child owns the console and Windows Ctrl+C must be ignored.
var ignoring_interrupts: std.atomic.Value(bool) = .init(false);

pub fn is_terminal_lost() bool {
    return terminal_lost.load(.acquire);
}

pub fn mark_terminal_lost() void {
    terminal_lost.store(true, .release);
}

const WindowsState = if (is_windows) struct {
    in_handle: windows.HANDLE = undefined,
    out_handle: windows.HANDLE = undefined,
    wake_event: windows.HANDLE = undefined,
    decoder: ConsoleInputDecoder = .{},
    last_size: CellSize = .{ .columns = 0, .rows = 0 },
} else void;

pub const Tty = struct {
    fd: if (is_windows) void else posix.fd_t = if (is_windows) {} else -1,
    wake_read: if (is_windows) void else posix.fd_t = if (is_windows) {} else -1,
    win: WindowsState = if (is_windows) .{} else {},
    out: [OUTPUT_BYTES_MAX]u8 = undefined,
    out_len: u32 = 0,

    /// Open the device, set raw mode and enter the alternate screen. One terminal per process.
    pub fn open(t: *Tty, options: Options) Error!void {
        if (is_windows) return t.open_windows(options);
        if (saved.fd != -1) return error.AlreadyOpen;
        const fd = c.open(options.path, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
        if (fd < 0) return error.NotATerminal;
        errdefer _ = c.close(fd);
        const original = posix.tcgetattr(fd) catch return error.NotATerminal;

        var wake: [2]posix.fd_t = undefined;
        if (c.pipe(&wake) != 0) return error.SetupFailed;
        errdefer for (wake) |end| {
            _ = c.close(end);
        };
        for (wake) |end| try unix.set_descriptor_flags(end);

        saved = .{
            .fd = fd,
            .wake_write = wake[1],
            .original = original,
            .raw = unix.make_raw(original),
        };
        modes(&saved.enter, &saved.enter_len, options, .enter);
        modes(&saved.leave, &saved.leave_len, options, .leave);
        errdefer saved = .{};
        terminal_lost.store(false, .release);
        t.* = .{ .fd = fd, .wake_read = wake[0] };
        install_handlers();
        errdefer uninstall_handlers();
        if (!enter()) return error.SetupFailed;
    }

    fn open_windows(t: *Tty, options: Options) Error!void {
        if (saved.in_handle != null) return error.AlreadyOpen;
        const in_handle = win.get_console_handle(win.STD_INPUT_HANDLE) orelse {
            return error.NotATerminal;
        };
        const out_handle = win.get_console_handle(win.STD_OUTPUT_HANDLE) orelse {
            return error.NotATerminal;
        };
        var original_in_mode: windows.DWORD = 0;
        if (win.GetConsoleMode(in_handle, &original_in_mode) == .FALSE) return error.NotATerminal;
        var original_out_mode: windows.DWORD = 0;
        if (win.GetConsoleMode(out_handle, &original_out_mode) == .FALSE) {
            return error.NotATerminal;
        }

        const wake_event = win.CreateEventW(null, .TRUE, .FALSE, null) orelse {
            return error.SetupFailed;
        };
        errdefer _ = win.CloseHandle(wake_event);

        var info: ConsoleScreenBufferInfo = undefined;
        const initial_size: CellSize = if (win.GetConsoleScreenBufferInfo(
            out_handle,
            &info,
        ) != .FALSE)
            cell_size_from_console_info(info)
        else
            .{ .columns = 80, .rows = 24 };

        saved = .{
            .in_handle = in_handle,
            .out_handle = out_handle,
            .wake_event = wake_event,
            .original_in_mode = original_in_mode,
            .raw_in_mode = make_windows_input_mode(original_in_mode, options.mouse),
            .original_out_mode = original_out_mode,
            .raw_out_mode = make_windows_output_mode(original_out_mode),
            .original_in_cp = win.GetConsoleCP(),
            .original_out_cp = win.GetConsoleOutputCP(),
        };
        modes(&saved.enter, &saved.enter_len, options, .enter);
        modes(&saved.leave, &saved.leave_len, options, .leave);
        errdefer saved = .{};

        terminal_lost.store(false, .release);
        resized.store(false, .release);
        ctrl_c_pending.store(false, .release);
        ignoring_interrupts.store(false, .release);
        t.* = .{
            .win = .{
                .in_handle = in_handle,
                .out_handle = out_handle,
                .wake_event = wake_event,
                .last_size = initial_size,
            },
        };
        install_handlers();
        errdefer uninstall_handlers();
        if (!enter()) return error.SetupFailed;
    }

    /// Restore the terminal and close the device. Safe after a failed restore.
    pub fn close(t: *Tty) void {
        if (is_windows) {
            assert(saved.in_handle == t.win.in_handle and saved.out_handle == t.win.out_handle);
            restore();
            uninstall_handlers();
            _ = win.CloseHandle(t.win.wake_event);
            saved = .{};
            t.* = undefined;
            return;
        }
        assert(saved.fd == t.fd);
        restore();
        uninstall_handlers();
        _ = c.close(t.wake_read);
        _ = c.close(saved.wake_write);
        _ = c.close(t.fd);
        saved = .{};
        t.* = undefined;
    }

    /// Alias of `close` for Zig `deinit` conventions.
    pub fn deinit(t: *Tty) void {
        t.close();
    }

    /// The size in cells.
    pub fn size(t: *const Tty) Error!CellSize {
        if (is_windows) {
            var info: ConsoleScreenBufferInfo = undefined;
            if (win.GetConsoleScreenBufferInfo(t.win.out_handle, &info) == .FALSE) {
                if (is_windows_terminal_loss_error(win.GetLastError())) return error.TerminalLost;
                return error.NotATerminal;
            }
            return cell_size_from_console_info(info);
        }
        var window: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = c.ioctl(t.fd, @bitCast(@as(u32, c.T.IOCGWINSZ)), &window);
        if (rc != 0) {
            if (is_terminal_loss_errno(c.errno(rc))) return error.TerminalLost;
            return error.NotATerminal;
        }
        return .{
            .columns = window.col,
            .rows = window.row,
            .width_px = window.xpixel,
            .height_px = window.ypixel,
        };
    }

    /// Wait for input, a resize or one of `handles` (descriptors/handles to read, at most
    /// HANDLES_MAX), at most `timeout_ms` (null: no limit).
    pub fn wait(t: *Tty, timeout_ms: ?u32, handles: []const posix.fd_t) Error!Ready {
        if (handles.len > HANDLES_MAX) return error.TooManyHandles;
        if (is_terminal_lost()) return .{ .hangup = true };
        if (is_windows) return t.wait_windows(timeout_ms, handles);

        var ready: Ready = .{};
        // A queued resize must not hide terminal EOF from the caller.
        const timeout: i32 = if (resized.load(.acquire)) 0 else if (timeout_ms) |ms|
            @intCast(@min(ms, std.math.maxInt(i32)))
        else
            -1;
        var fds: [HANDLES_MAX + 2]posix.fd_t = undefined;
        fds[0] = t.fd;
        fds[1] = t.wake_read;
        @memcpy(fds[2..][0..handles.len], handles);
        const waited = try unix.wait_readable(fds[0 .. handles.len + 2], timeout);
        ready.hangup = waited.hangup or is_terminal_lost();
        ready.input = waited.readable & 1 != 0;
        if (waited.readable & 2 != 0) unix.drain(t.wake_read);
        ready.handles = @truncate(waited.readable >> 2);
        ready.resize = resized.swap(false, .acq_rel);
        // A resize may also have interrupted the wait before it reported readable fds.
        if (ready.resize and !ready.input and !ready.hangup) {
            const probe_wait = try unix.wait_readable(fds[0..1], 0);
            ready.input = probe_wait.readable != 0;
            ready.hangup = probe_wait.hangup;
        }
        return ready;
    }

    fn wait_windows(t: *Tty, timeout_ms: ?u32, handles: []const posix.fd_t) Error!Ready {
        const SPURIOUS_WAKES_MAX = 64;
        var wait_handles: [HANDLES_MAX + 2]windows.HANDLE = undefined;
        wait_handles[0] = t.win.in_handle;
        wait_handles[1] = t.win.wake_event;
        @memcpy(wait_handles[2..][0..handles.len], handles);
        const total_handles: windows.DWORD = @intCast(handles.len + 2);

        const deadline_ms: ?u64 = if (timeout_ms) |ms|
            win.GetTickCount64() + @as(u64, ms)
        else
            null;

        var spurious_wakes: u32 = 0;
        while (true) {
            if (is_terminal_lost()) return .{ .hangup = true };
            if (try t.check_console_resize()) resized.store(true, .release);

            const has_pending = t.win.decoder.available() > 0 or
                ctrl_c_pending.load(.acquire) or
                resized.load(.acquire);
            const slice_ms: windows.DWORD = if (has_pending)
                0
            else if (deadline_ms) |deadline| blk: {
                const now = win.GetTickCount64();
                const rem: u64 = if (now >= deadline)
                    0
                else
                    @min(deadline - now, WINDOWS_RESIZE_POLL_MS);
                break :blk @intCast(rem);
            } else WINDOWS_RESIZE_POLL_MS;

            const rc = win.WaitForMultipleObjects(
                total_handles,
                &wait_handles,
                .FALSE,
                slice_ms,
            );
            if (rc == win.WAIT_FAILED) {
                if (is_windows_terminal_loss_error(win.GetLastError())) {
                    return .{ .hangup = true };
                }
                return error.WaitFailed;
            }

            var ready: Ready = .{};
            if (rc == win.WAIT_TIMEOUT) {
                if (is_terminal_lost()) return .{ .hangup = true };
                if (try t.check_console_resize()) resized.store(true, .release);
                ready.input = t.win.decoder.available() > 0 or ctrl_c_pending.load(.acquire);
                ready.resize = resized.swap(false, .acq_rel);
                if (ready.input or ready.resize) return ready;
                if (deadline_ms) |deadline| {
                    if (win.GetTickCount64() >= deadline) return ready;
                }
                if (timeout_ms != null and timeout_ms.? == 0) return ready;
                continue;
            }

            const wake_ready = rc == win.WAIT_OBJECT_0 + 1 or
                win.WaitForSingleObject(t.win.wake_event, 0) == win.WAIT_OBJECT_0;
            if (wake_ready) _ = win.ResetEvent(t.win.wake_event);

            const in_ready = rc == win.WAIT_OBJECT_0 or
                win.WaitForSingleObject(t.win.in_handle, 0) == win.WAIT_OBJECT_0;
            if (in_ready) {
                const alive = try t.pump_console_input();
                if (!alive) return .{ .hangup = true };
            }

            for (handles, 0..) |handle, index| {
                const slot = win.WAIT_OBJECT_0 + 2 + @as(windows.DWORD, @intCast(index));
                if (rc == slot or win.WaitForSingleObject(handle, 0) == win.WAIT_OBJECT_0) {
                    ready.handles |= @as(u8, 1) << @intCast(index);
                }
            }

            const event_resize = t.win.decoder.take_resize();
            const polled_resize = try t.check_console_resize();
            if (event_resize or polled_resize) resized.store(true, .release);

            ready.hangup = is_terminal_lost();
            ready.input = t.win.decoder.available() > 0 or ctrl_c_pending.load(.acquire);
            ready.resize = resized.swap(false, .acq_rel);
            if (ready.hangup or ready.input or ready.resize or ready.handles != 0) {
                return ready;
            }

            spurious_wakes += 1;
            if (spurious_wakes >= SPURIOUS_WAKES_MAX) return ready;
            if (deadline_ms) |deadline| {
                if (win.GetTickCount64() >= deadline) return ready;
            }
        }
    }

    fn pump_console_input(t: *Tty) Error!bool {
        var pending: windows.DWORD = 0;
        if (win.GetNumberOfConsoleInputEvents(t.win.in_handle, &pending) == .FALSE) {
            if (is_windows_terminal_loss_error(win.GetLastError())) return false;
            return error.ReadFailed;
        }
        var remaining: usize = pending;
        const BATCH_MAX = 32;
        var records: [BATCH_MAX]InputRecord = undefined;
        for (0..16) |_| {
            if (remaining == 0) break;
            if (t.win.decoder.free_space() < 128) break;
            const want: windows.DWORD = @intCast(@min(remaining, BATCH_MAX));
            var got: windows.DWORD = 0;
            if (win.ReadConsoleInputW(t.win.in_handle, &records, want, &got) == .FALSE) {
                if (is_windows_terminal_loss_error(win.GetLastError())) return false;
                return error.ReadFailed;
            }
            if (got == 0) break;
            for (records[0..got]) |record| t.win.decoder.feed_record(record);
            remaining -|= got;
        }
        return true;
    }

    fn check_console_resize(t: *Tty) Error!bool {
        var info: ConsoleScreenBufferInfo = undefined;
        if (win.GetConsoleScreenBufferInfo(t.win.out_handle, &info) == .FALSE) {
            if (is_windows_terminal_loss_error(win.GetLastError())) return error.TerminalLost;
            return false;
        }
        const current = cell_size_from_console_info(info);
        if (current.columns != t.win.last_size.columns or current.rows != t.win.last_size.rows) {
            t.win.last_size = current;
            return true;
        }
        return false;
    }

    /// Read what the terminal sent: 0 when nothing waits, null when the terminal is gone (the
    /// end of the file, or EIO/EPIPE/ENXIO after the other side closed without SIGHUP). After
    /// null the descriptor stays readable, so a loop that goes on would spin: it must end.
    pub fn read(t: *Tty, buffer: []u8) Error!?usize {
        assert(buffer.len > 0);
        if (is_windows) {
            if (is_terminal_lost()) return null;
            if (ctrl_c_pending.swap(false, .acq_rel)) {
                buffer[0] = 0x03;
                if (buffer.len > 1 and t.win.decoder.available() > 0) {
                    return 1 + t.win.decoder.drain(buffer[1..]);
                }
                return 1;
            }
            if (t.win.decoder.available() == 0) {
                const alive = try t.pump_console_input();
                if (!alive) return null;
                if (t.win.decoder.take_resize()) resized.store(true, .release);
            }
            return t.win.decoder.drain(buffer);
        }
        const count = c.read(t.fd, buffer.ptr, buffer.len);
        if (count == 0) return null;
        if (count < 0) {
            const err = c.errno(count);
            switch (err) {
                .AGAIN, .INTR => return 0,
                else => {
                    if (is_terminal_loss_errno(err)) return null;
                    return error.ReadFailed;
                },
            }
        }
        return @intCast(count);
    }

    fn output_handle(t: *const Tty) posix.fd_t {
        return if (is_windows) t.win.out_handle else t.fd;
    }

    /// Queue bytes for the next flush.
    pub fn write(t: *Tty, bytes: []const u8) Error!void {
        if (t.out_len + bytes.len > t.out.len) try t.flush();
        if (bytes.len > t.out.len) return write_all(t.output_handle(), bytes);
        @memcpy(t.out[t.out_len..][0..bytes.len], bytes);
        t.out_len += @intCast(bytes.len);
    }

    /// Set mode 2027 (grapheme clusters) now and after a resume; reset it at the restore.
    pub fn grapheme_clusters_on(t: *Tty) Error!void {
        const on = "\x1b[?2027h";
        const off = "\x1b[?2027l";
        if (saved.enter_len + on.len > MODES_BYTES_MAX) return error.SetupFailed;
        if (saved.leave_len + off.len > MODES_BYTES_MAX) return error.SetupFailed;
        @memcpy(saved.enter[saved.enter_len..][0..on.len], on);
        saved.enter_len += on.len;
        // The bytes first, then the length: a signal sees the old or the new sequence.
        @memcpy(saved.leave[saved.leave_len..][0..off.len], off);
        saved.leave_len += off.len;
        try t.write(on);
    }

    /// Write the queued bytes in one write (more only after a partial write).
    pub fn flush(t: *Tty) Error!void {
        const len = t.out_len;
        t.out_len = 0;
        try write_all(t.output_handle(), t.out[0..len]);
    }
};

/// The panic hook of a TUI binary: restore first, so the message shows on the main screen.
/// Use it as `pub const panic = std.debug.FullPanic(tui.tty.panic);` in the root file.
pub fn panic(message: []const u8, first_trace_address: ?usize) noreturn {
    restore();
    std.debug.defaultPanic(message, first_trace_address);
}

/// Ctrl+Z: restore the terminal and stop as SIGTSTP does (its handler restores). The process
/// goes on here after SIGCONT; the continue handler has entered the terminal again, unless the
/// process goes on as a background job. No-op on Windows (no POSIX job control).
pub fn stop_process() void {
    if (is_windows) return;
    continued.store(false, .release);
    _ = c.raise(.TSTP);
    if (continued.load(.acquire)) return;
    // No stop came: the system drops SIGTSTP in an orphaned process group (a session that
    // `script` or `setsid` starts). Take the terminal again at once.
    if (unix.handled[unix.signal_index(.TSTP).?]) unix.install(.TSTP);
    if (!unix.is_foreground()) return;
    // The screen is new: the resize event makes the app draw all of it.
    if (enter()) wake_resize();
}

/// Ctrl+G: a child in this process group has the terminal that `restore` gave back. Its
/// Ctrl+C and Ctrl+\ reach this process too and must not end it. Call it after the spawn:
/// an ignored signal stays ignored across exec.
pub fn ignore_interrupts() void {
    if (is_windows) {
        ignoring_interrupts.store(true, .release);
        return;
    }
    const ignore: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    for (unix.INTERRUPT_SIGNALS) |sig| {
        if (unix.handled[unix.signal_index(sig).?]) posix.sigaction(sig, &ignore, null);
    }
}

/// After the child: handle the interrupts again and enter raw mode; false when the mode
/// change failed.
pub fn take_back() bool {
    if (is_windows) {
        ignoring_interrupts.store(false, .release);
        return enter();
    }
    for (unix.INTERRUPT_SIGNALS) |sig| {
        if (unix.handled[unix.signal_index(sig).?]) unix.install(sig);
    }
    return enter();
}

/// True while the terminal is in raw mode on the alternate screen.
pub fn active() bool {
    return entered.load(.acquire);
}

/// Leave the alternate screen and restore the saved terminal modes. Idempotent and safe in a
/// signal or console control handler: no allocation and no locks.
pub fn restore() void {
    if (!entered.swap(false, .acq_rel)) return;
    if (is_windows) {
        const out_handle = saved.out_handle orelse return;
        win.write_best_effort(out_handle, CANCEL);
        win.write_best_effort(out_handle, saved.leave[0..saved.leave_len]);
        _ = win.SetConsoleMode(out_handle, saved.original_out_mode);
        if (saved.in_handle) |in_handle| {
            _ = win.SetConsoleMode(in_handle, saved.original_in_mode);
        }
        if (saved.original_out_cp != 0) _ = win.SetConsoleOutputCP(saved.original_out_cp);
        if (saved.original_in_cp != 0) _ = win.SetConsoleCP(saved.original_in_cp);
        return;
    }
    // A background job restores too (an end signal, the exit): with SIGTTOU blocked, the
    // writes and tcsetattr go through and do not stop the process.
    var ttou = posix.sigemptyset();
    posix.sigaddset(&ttou, .TTOU);
    var mask_before: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &ttou, &mask_before);
    defer posix.sigprocmask(posix.SIG.SETMASK, &mask_before, null);
    _ = c.write(saved.fd, CANCEL, CANCEL.len);
    _ = c.write(saved.fd, &saved.leave, saved.leave_len);
    _ = c.tcsetattr(saved.fd, .FLUSH, &saved.original);
}

/// Set raw mode and enter the alternate screen; false when the mode change failed.
/// Safe in a signal handler.
fn enter() bool {
    if (entered.swap(true, .acq_rel)) return true;
    if (is_windows) {
        const in_handle = saved.in_handle orelse {
            entered.store(false, .release);
            return false;
        };
        const out_handle = saved.out_handle orelse {
            entered.store(false, .release);
            return false;
        };
        if (win.SetConsoleMode(in_handle, saved.raw_in_mode) == .FALSE) {
            entered.store(false, .release);
            return false;
        }
        if (win.SetConsoleMode(out_handle, saved.raw_out_mode) == .FALSE) {
            const fallback = saved.raw_out_mode & ~ConsoleOutputMode.DISABLE_NEWLINE_AUTO_RETURN;
            if (win.SetConsoleMode(out_handle, fallback) == .FALSE) {
                _ = win.SetConsoleMode(in_handle, saved.original_in_mode);
                entered.store(false, .release);
                return false;
            }
        }
        _ = win.SetConsoleCP(win.CP_UTF8);
        win.write_best_effort(out_handle, saved.enter[0..saved.enter_len]);
        return true;
    }
    if (c.tcsetattr(saved.fd, .FLUSH, &saved.raw) != 0) {
        entered.store(false, .release);
        return false;
    }
    _ = c.write(saved.fd, &saved.enter, saved.enter_len);
    return true;
}

const Direction = enum { enter, leave };

/// The mode sequences. The kitty keyboard stack is per screen, so its push comes after the
/// alternate screen and its pop before the alternate screen ends.
fn modes(buffer: *[MODES_BYTES_MAX]u8, len: *u8, options: Options, direction: Direction) void {
    var w: std.Io.Writer = .fixed(buffer);
    const parts = [_]struct { on: bool, enter: []const u8, leave: []const u8 }{
        .{ .on = options.alternate_screen, .enter = "\x1b[?1049h", .leave = "\x1b[?1049l" },
        // The leave also sets the cursor shape back to the terminal's default (DECSCUSR 0).
        .{ .on = true, .enter = "\x1b[?25l", .leave = "\x1b[0 q\x1b[?25h" },
        .{ .on = true, .enter = "\x1b[?2004h", .leave = "\x1b[?2004l" },
        .{
            .on = options.mouse,
            .enter = "\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h",
            .leave = "\x1b[?1006l\x1b[?1003l\x1b[?1002l\x1b[?1000l",
        },
        .{ .on = options.focus, .enter = "\x1b[?1004h", .leave = "\x1b[?1004l" },
        // The window title: push it, pop it at the end.
        .{ .on = true, .enter = "\x1b[22;0t", .leave = "\x1b[23;0t" },
        .{ .on = options.kitty_keyboard, .enter = "\x1b[>1u\x1b[?u", .leave = "\x1b[<u" },
    };
    switch (direction) {
        .enter => for (parts) |part| {
            if (part.on) w.writeAll(part.enter) catch unreachable;
        },
        .leave => for (0..parts.len) |index| {
            const part = parts[parts.len - 1 - index];
            if (part.on) w.writeAll(part.leave) catch unreachable;
        },
    }
    len.* = @intCast(w.end);
}

/// Write every byte of `bytes` to `fd`; returns `error.TerminalLost` on lost terminal or pipe.
pub fn write_all(fd: posix.fd_t, bytes: []const u8) Error!void {
    if (is_windows) {
        var done: usize = 0;
        for (0..WRITES_MAX) |_| {
            if (done == bytes.len) return;
            const chunk: windows.DWORD = @intCast(@min(bytes.len - done, std.math.maxInt(u32)));
            var written: windows.DWORD = 0;
            if (win.WriteFile(fd, bytes[done..].ptr, chunk, &written, null) == .FALSE) {
                if (is_windows_terminal_loss_error(win.GetLastError())) return error.TerminalLost;
                return error.WriteFailed;
            }
            done += written;
        }
        if (done < bytes.len) return error.WriteFailed;
        return;
    }
    var done: usize = 0;
    for (0..WRITES_MAX) |_| {
        if (done == bytes.len) return;
        const written = c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (written < 0) {
            const err = c.errno(written);
            switch (err) {
                .INTR, .AGAIN => continue,
                else => {
                    if (is_terminal_loss_errno(err)) return error.TerminalLost;
                    return error.WriteFailed;
                },
            }
        }
        done += @intCast(written);
    }
    if (done < bytes.len) return error.WriteFailed;
}

fn install_handlers() void {
    if (is_windows) {
        win.install_ctrl_handler();
        return;
    }
    unix.install_handlers();
}

fn uninstall_handlers() void {
    if (is_windows) {
        win.uninstall_ctrl_handler();
        return;
    }
    unix.uninstall_handlers();
}

fn wake_resize() void {
    resized.store(true, .release);
    if (is_windows) {
        win.wake_signal();
        return;
    }
    const byte = [1]u8{0};
    _ = c.write(saved.wake_write, &byte, 1);
}

const win = if (is_windows) struct {
    const STD_INPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -10));
    const STD_OUTPUT_HANDLE: windows.DWORD = @bitCast(@as(i32, -11));
    const CP_UTF8: windows.UINT = 65001;
    const WAIT_OBJECT_0: windows.DWORD = 0x00000000;
    const WAIT_TIMEOUT: windows.DWORD = 0x00000102;
    const WAIT_FAILED: windows.DWORD = 0xFFFFFFFF;
    const HandlerRoutine = *const fn (ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL;

    extern "kernel32" fn GetStdHandle(
        nStdHandle: windows.DWORD,
    ) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn GetConsoleMode(
        hConsoleHandle: windows.HANDLE,
        lpMode: *windows.DWORD,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn SetConsoleMode(
        hConsoleHandle: windows.HANDLE,
        dwMode: windows.DWORD,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetConsoleScreenBufferInfo(
        hConsoleOutput: windows.HANDLE,
        lpConsoleScreenBufferInfo: *ConsoleScreenBufferInfo,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetNumberOfConsoleInputEvents(
        hConsoleInput: windows.HANDLE,
        lpcNumberOfEvents: *windows.DWORD,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn ReadConsoleInputW(
        hConsoleInput: windows.HANDLE,
        lpBuffer: [*]InputRecord,
        nLength: windows.DWORD,
        lpNumberOfEventsRead: *windows.DWORD,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn WriteFile(
        hFile: windows.HANDLE,
        lpBuffer: [*]const u8,
        nNumberOfBytesToWrite: windows.DWORD,
        lpNumberOfBytesWritten: ?*windows.DWORD,
        lpOverlapped: ?*anyopaque,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetLastError() callconv(.winapi) windows.DWORD;
    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: ?HandlerRoutine,
        add: windows.BOOL,
    ) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn CreateEventW(
        lpEventAttributes: ?*anyopaque,
        bManualReset: windows.BOOL,
        bInitialState: windows.BOOL,
        lpName: ?[*:0]const u16,
    ) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetEvent(hEvent: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn ResetEvent(hEvent: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn CloseHandle(hObject: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn WaitForSingleObject(
        hHandle: windows.HANDLE,
        dwMilliseconds: windows.DWORD,
    ) callconv(.winapi) windows.DWORD;
    extern "kernel32" fn WaitForMultipleObjects(
        nCount: windows.DWORD,
        lpHandles: [*]const windows.HANDLE,
        bWaitAll: windows.BOOL,
        dwMilliseconds: windows.DWORD,
    ) callconv(.winapi) windows.DWORD;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn GetConsoleCP() callconv(.winapi) windows.UINT;
    extern "kernel32" fn SetConsoleCP(wCodePageID: windows.UINT) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) windows.UINT;
    extern "kernel32" fn SetConsoleOutputCP(
        wCodePageID: windows.UINT,
    ) callconv(.winapi) windows.BOOL;

    fn get_console_handle(kind: windows.DWORD) ?windows.HANDLE {
        const handle = GetStdHandle(kind) orelse return null;
        if (handle == windows.INVALID_HANDLE_VALUE) return null;
        return handle;
    }

    fn write_best_effort(handle: windows.HANDLE, bytes: []const u8) void {
        var done: usize = 0;
        for (0..WRITES_MAX) |_| {
            if (done == bytes.len) return;
            const chunk: windows.DWORD = @intCast(@min(bytes.len - done, std.math.maxInt(u32)));
            var written: windows.DWORD = 0;
            if (WriteFile(handle, bytes[done..].ptr, chunk, &written, null) == .FALSE) return;
            if (written == 0) return;
            done += written;
        }
    }

    fn wake_signal() void {
        if (saved.wake_event) |event| _ = SetEvent(event);
    }

    fn on_ctrl(ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL {
        const action = classify_console_ctrl_event(
            ctrl_type,
            ignoring_interrupts.load(.acquire),
        );
        switch (action) {
            .ignore => {
                const kind = std.enums.fromInt(ConsoleCtrlEvent, ctrl_type) orelse {
                    return .FALSE;
                };
                return if (kind == .ctrl_c) .TRUE else .FALSE;
            },
            .ctrl_c => {
                if (ctrl_c_pending.swap(true, .acq_rel)) {
                    // A second Ctrl+C arrived before the first was read: restore and exit.
                    restore();
                    mark_terminal_lost();
                }
                wake_signal();
                return .TRUE;
            },
            .terminate => {
                restore();
                mark_terminal_lost();
                wake_signal();
                return .TRUE;
            },
        }
    }

    fn install_ctrl_handler() void {
        _ = SetConsoleCtrlHandler(on_ctrl, .TRUE);
    }

    fn uninstall_ctrl_handler() void {
        _ = SetConsoleCtrlHandler(on_ctrl, .FALSE);
    }
} else struct {};

const unix = if (!is_windows) struct {
    extern "c" fn getpgrp() c.pid_t;
    extern "c" fn tcgetpgrp(fd: c_int) c.pid_t;
    extern "c" fn select(
        nfds: c_int,
        read: ?*FdSet,
        write: ?*FdSet,
        errors: ?*FdSet,
        timeout: ?*c.timeval,
    ) c_int;

    /// The signals that end the process: restore, then the action from before (the default one
    /// ends the process with the same signal, so the exit status stays true).
    const END_SIGNALS = [_]posix.SIG{
        .INT, .TERM, .HUP, .QUIT, .SEGV, .BUS, .FPE, .ILL, .TRAP, .ABRT,
    };
    /// Every signal with a handler: the end signals, then stop, continue and resize.
    const SIGNALS = END_SIGNALS ++ [_]posix.SIG{ .TSTP, .CONT, .WINCH };
    /// The keys of a cooked terminal that signal the whole foreground process group.
    const INTERRUPT_SIGNALS = [_]posix.SIG{ .INT, .QUIT };

    var previous_actions: [SIGNALS.len]posix.Sigaction = undefined;
    var handled: [SIGNALS.len]bool = @splat(false);
    var previous_pipe_action: posix.Sigaction = undefined;
    var pipe_ignored: bool = false;

    /// The descriptors one wait watches: the terminal, the wake pipe and the handles.
    const WAIT_FDS_MAX = HANDLES_MAX + 2;
    /// Bit i of the result: descriptor i.
    const ReadableMask = u16;

    comptime {
        assert(WAIT_FDS_MAX <= @bitSizeOf(ReadableMask));
    }

    const WaitResult = struct {
        readable: ReadableMask = 0,
        hangup: bool = false,
    };

    /// The Darwin `fd_set`: 1024 bits in 32-bit words.
    const FdSet = extern struct {
        const FDS_MAX = 1024;
        words: [FDS_MAX / 32]i32 = @splat(0),

        fn add(set: *FdSet, fd: posix.fd_t) void {
            const index: usize = @intCast(fd);
            set.words[index / 32] |= @as(i32, 1) << @intCast(index % 32);
        }

        fn has(set: *const FdSet, fd: posix.fd_t) bool {
            const index: usize = @intCast(fd);
            return set.words[index / 32] & (@as(i32, 1) << @intCast(index % 32)) != 0;
        }
    };

    fn make_raw(original: posix.termios) posix.termios {
        var raw = original;
        raw.iflag.IGNBRK = false;
        raw.iflag.BRKINT = false;
        raw.iflag.PARMRK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.INLCR = false;
        raw.iflag.IGNCR = false;
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.lflag.ECHO = false;
        raw.lflag.ECHONL = false;
        raw.lflag.ICANON = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.cflag.CSIZE = .CS8;
        raw.cflag.PARENB = false;
        raw.cc[@backingInt(posix.V.MIN)] = 1;
        raw.cc[@backingInt(posix.V.TIME)] = 0;
        return raw;
    }

    fn set_descriptor_flags(fd: posix.fd_t) Error!void {
        const status = c.fcntl(fd, c.F.GETFL);
        if (status < 0) return error.SetupFailed;
        const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
        if (c.fcntl(fd, c.F.SETFL, status | nonblock) != 0) return error.SetupFailed;
        if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return error.SetupFailed;
    }

    fn drain(fd: posix.fd_t) void {
        var buffer: [64]u8 = undefined;
        for (0..16) |_| {
            if (c.read(fd, &buffer, buffer.len) <= 0) return;
        }
    }

    /// Wait until one of the descriptors can be read; bit i of `readable` is `fds[i]`. A hang-up
    /// or error on the terminal descriptor (`fds[0]`) without pending input sets `hangup` so
    /// callers exit cleanly without spinning. macOS uses `select`: its `poll` does not work on
    /// terminal devices. An interrupt by a signal returns with nothing ready.
    fn wait_readable(fds: []const posix.fd_t, timeout_ms: i32) Error!WaitResult {
        assert(fds.len > 0 and fds.len <= WAIT_FDS_MAX);
        var result: WaitResult = .{};
        if (builtin.os.tag.isDarwin()) {
            var set: FdSet = .{};
            var err_set: FdSet = .{};
            var fd_max: posix.fd_t = 0;
            for (fds) |fd| {
                if (fd < 0 or fd >= FdSet.FDS_MAX) return error.WaitFailed;
                set.add(fd);
                fd_max = @max(fd_max, fd);
            }
            err_set.add(fds[0]);
            var timeout: c.timeval = .{
                .sec = @divTrunc(timeout_ms, 1000),
                .usec = @rem(timeout_ms, 1000) * 1000,
            };
            const rc = select(
                fd_max + 1,
                &set,
                null,
                &err_set,
                if (timeout_ms < 0) null else &timeout,
            );
            if (rc < 0) {
                const err = c.errno(rc);
                if (err == .INTR) return .{};
                if (err == .BADF or is_terminal_loss_errno(err)) return error.TerminalLost;
                return error.WaitFailed;
            }
            for (fds, 0..) |fd, index| {
                if (set.has(fd)) result.readable |= @as(ReadableMask, 1) << @intCast(index);
            }
            if (err_set.has(fds[0]) and (result.readable & 1) == 0) result.hangup = true;
            return result;
        }
        var poll_fds: [WAIT_FDS_MAX]posix.pollfd = undefined;
        for (fds, 0..) |fd, index| {
            poll_fds[index] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
        }
        const rc = c.poll(&poll_fds, @intCast(fds.len), timeout_ms);
        if (rc < 0) {
            if (c.errno(rc) == .INTR) return .{};
            return error.WaitFailed;
        }
        const hup_mask = posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL;
        const ready_mask = posix.POLL.IN | hup_mask;
        if (poll_fds[0].revents & hup_mask != 0 and poll_fds[0].revents & posix.POLL.IN == 0) {
            result.hangup = true;
        }
        for (poll_fds[0..fds.len], 0..) |poll_fd, index| {
            if (index == 0 and result.hangup) continue;
            if (poll_fd.revents & ready_mask != 0) {
                result.readable |= @as(ReadableMask, 1) << @intCast(index);
            }
        }
        return result;
    }

    fn signal_index(sig: posix.SIG) ?usize {
        for (SIGNALS, 0..) |known, index| {
            if (known == sig) return index;
        }
        return null;
    }

    fn handler_for(sig: posix.SIG) posix.Sigaction.handler_fn {
        return switch (sig) {
            .TSTP => on_stop,
            .CONT => on_continue,
            .WINCH => on_resize,
            else => on_end,
        };
    }

    fn install_handlers() void {
        for (SIGNALS, 0..) |sig, index| {
            posix.sigaction(sig, null, &previous_actions[index]);
            // A signal the parent ignores (nohup) stays ignored.
            if (previous_actions[index].handler.handler == posix.SIG.IGN) continue;
            install(sig);
            handled[index] = true;
        }
        // Ignore SIGPIPE while the terminal is open so writes to a lost terminal/pipe return
        // EPIPE (`error.TerminalLost`) and restore cleanly instead of terminating abruptly.
        posix.sigaction(.PIPE, null, &previous_pipe_action);
        if (previous_pipe_action.handler.handler != posix.SIG.IGN) {
            const ignore: posix.Sigaction = .{
                .handler = .{ .handler = posix.SIG.IGN },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(.PIPE, &ignore, null);
            pipe_ignored = true;
        }
    }

    fn install(sig: posix.SIG) void {
        const action: posix.Sigaction = .{
            .handler = .{ .handler = handler_for(sig) },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        };
        posix.sigaction(sig, &action, null);
    }

    fn uninstall_handlers() void {
        if (pipe_ignored) {
            posix.sigaction(.PIPE, &previous_pipe_action, null);
            pipe_ignored = false;
        }
        for (SIGNALS, 0..) |sig, index| {
            if (!handled[index]) continue;
            posix.sigaction(sig, &previous_actions[index], null);
            handled[index] = false;
        }
    }

    /// A signal handler must keep errno for the code it interrupts.
    fn errno_save() c_int {
        return c._errno().*;
    }

    fn errno_load(value: c_int) void {
        c._errno().* = value;
    }

    fn on_end(sig: posix.SIG) callconv(.c) void {
        const errno_before = errno_save();
        defer errno_load(errno_before);
        restore();
        const index = signal_index(sig) orelse return;
        // The signal stays blocked until the handler returns; then the action from before runs.
        posix.sigaction(sig, &previous_actions[index], null);
        handled[index] = false;
        _ = c.raise(sig);
    }

    fn on_stop(sig: posix.SIG) callconv(.c) void {
        const errno_before = errno_save();
        defer errno_load(errno_before);
        restore();
        const default: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(sig, &default, null);
        _ = c.raise(sig);
    }

    fn on_continue(_: posix.SIG) callconv(.c) void {
        const errno_before = errno_save();
        defer errno_load(errno_before);
        continued.store(true, .release);
        install(.TSTP);
        if (entered.load(.acquire)) return;
        // A background job (`bg`) must not take the terminal: tcsetattr would stop it with
        // SIGTTOU, and raw mode would break the shell. It enters at the SIGCONT of `fg`.
        if (!is_foreground()) return;
        if (!enter()) return;
        // The screen is new: the resize event makes the app draw all of it.
        wake_resize();
    }

    /// The process group of the terminal is ours. A terminal that is not the controlling one has
    /// no foreground group: it sends no SIGTTOU, so it counts as ours.
    fn is_foreground() bool {
        const group = tcgetpgrp(saved.fd);
        if (group < 0) return true;
        return group == getpgrp();
    }

    fn on_resize(_: posix.SIG) callconv(.c) void {
        const errno_before = errno_save();
        defer errno_load(errno_before);
        wake_resize();
    }
} else struct {};

test {
    _ = @import("tty_test.zig");
}

test "the mode sequences: the order to enter and the reverse order to leave" {
    var buffer: [MODES_BYTES_MAX]u8 = undefined;
    var len: u8 = 0;
    modes(&buffer, &len, .{}, .enter);
    try std.testing.expectEqualStrings(
        "\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h\x1b[?1004h" ++
            "\x1b[22;0t\x1b[>1u\x1b[?u",
        buffer[0..len],
    );
    modes(&buffer, &len, .{}, .leave);
    try std.testing.expectEqualStrings(
        "\x1b[<u\x1b[23;0t\x1b[?1004l\x1b[?1006l\x1b[?1003l\x1b[?1002l\x1b[?1000l\x1b[?2004l" ++
            "\x1b[0 q\x1b[?25h\x1b[?1049l",
        buffer[0..len],
    );
    modes(&buffer, &len, .{ .mouse = false, .focus = false, .kitty_keyboard = false }, .enter);
    try std.testing.expectEqualStrings("\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[22;0t", buffer[0..len]);
}
