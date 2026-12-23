//! The TUI renderer: terminal lifecycle, capability probe, resize handling, event polling,
//! clipboard/title sequences, and Ctrl+Z/Ctrl+C helpers.

const std = @import("std");
const cells = @import("cells.zig");
const diff = @import("diff.zig");
const event = @import("event.zig");
const tty = @import("tty.zig");
const input = @import("input.zig");
const graphics = @import("graphics.zig");

const assert = std.debug.assert;
const Buffer = cells.Buffer;

/// One read per wake: the device blocks, so a second read could wait. The rest of the bytes
/// wake the next wait.
const READ_BYTES_MAX = 4096;
/// The capability probe waits this long for the DA1 reply.
pub const PROBE_WAIT_MS: i64 = 100;
const PROBE_WAITS_MAX = 32;
/// The longest window title, in bytes.
pub const TITLE_BYTES_MAX = 256;
/// The longest text one OSC 52 copy takes: 87 384 bytes in base64. A longer copy does not go
/// out, because a cut copy would paste a part of the text with no sign.
pub const CLIPBOARD_BYTES_MAX = 64 << 10;
/// Environment variable carrying the OSC 7577 Program Resume Protocol token.
pub const OSC7577_ENV = "OSC7577_TOKEN";
/// Maximum valid byte length of an OSC 7577 resume token.
pub const OSC7577_TOKEN_BYTES_MAX = 256;
/// Wayland clipboard helper arguments: always request plain text.
pub const WL_COPY_ARGV = [_][]const u8{ "wl-copy", "--type", "text/plain" };

/// Why the TUI is blocked waiting on user input (OSC 7501).
pub const BlockedKind = enum(u8) {
    permission,
    question,
    login,

    /// Wire value of the OSC 7501 `kind` key (`permission`, `question`, `auth`).
    pub fn tag(kind: BlockedKind) []const u8 {
        return switch (kind) {
            .permission => "permission",
            .question => "question",
            .login => "auth",
        };
    }
};
/// Program Resume Protocol (OSC 7577) lifecycle action.
pub const ResumeAction = enum(u8) {
    @"suspend",
    @"resume",
    clear,

    pub fn tag(action: ResumeAction) []const u8 {
        return switch (action) {
            .@"suspend" => "suspend",
            .@"resume" => "resume",
            .clear => "clear",
        };
    }
};

pub const Options = struct {
    depth: diff.Depth = .truecolor,
    method: cells.WidthMethod = .wcwidth,
    /// Emit OSC 7501 blocked-state sequences when a TTY is open and color/status is enabled.
    osc_status: bool = true,
};
pub const Wake = union(enum) {
    input,
    handle: u32,
    timeout,
};

pub const WaitError = tty.Error || input.Error;

/// What the terminal said to the probe.
pub const ProbeReport = struct {
    /// The cursor went one column after the OSC 66 space: the terminal takes our widths.
    explicit_width: bool = false,
    /// The DECRPM state of mode 2027: 0 unknown, 1 set, 2 reset, 3 always set, 4 always reset.
    mode_2027: u8 = 0,
    /// The terminal takes kitty graphics.
    kitty_graphics: bool = false,
    terminal: input.Terminal = .other,
    /// DA1 came: every terminal answers it last.
    done: bool = false,

    pub fn add(report: *ProbeReport, reply: input.Reply) void {
        switch (reply) {
            .primary_attributes => report.done = true,
            .mode_report => |mode| if (mode.mode == 2027) {
                report.mode_2027 = mode.state;
            },
            // 0-based: the space moved the cursor from column 0 to column 1.
            .cursor_position => |position| report.explicit_width = position.column == 1,
            .kitty_graphics => |supported| report.kitty_graphics = supported,
            .terminal => |terminal| report.terminal = terminal,
            .kitty_keyboard => {},
        }
    }

    /// OSC 66 first, then mode 2027 when the terminal can set it, else wcwidth.
    pub fn method(report: *const ProbeReport) cells.WidthMethod {
        if (report.explicit_width) return .explicit;
        return switch (report.mode_2027) {
            1, 2, 3 => .grapheme_cluster,
            else => .wcwidth,
        };
    }
};

/// Ctrl+Z stops the process; the app does not get it.
pub fn is_stop(data: event.Data) bool {
    const key = switch (data) {
        .key => |key| key,
        else => return false,
    };
    if (key.code != .codepoint) return false;
    return key.codepoint == 'z' and key.mods.ctrl and !key.mods.alt and !key.mods.super;
}

/// OSC 52: the clipboard (`c`) gets `text` in base64, and ST ends the sequence.
pub fn clipboard_sequence(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    assert(text.len <= CLIPBOARD_BYTES_MAX);
    try w.writeAll("\x1b]52;c;");
    try std.base64.standard.Encoder.encodeWriter(w, text);
    try w.writeAll("\x1b\\");
}

const DumbTerm = enum { dumb };

/// True when the terminal environment permits OSC 7501 status notifications.
pub fn osc_status_enabled(no_color: ?[]const u8, term: ?[]const u8) bool {
    if (no_color) |value| {
        if (value.len > 0) return false;
    }
    if (term) |value| {
        if (std.meta.stringToEnum(DumbTerm, value) != null) return false;
    }
    return true;
}

/// OSC 7501: notify terminal multiplexers/wrappers when waiting on user input, or clear state.
pub fn blocked_sequence(w: *std.Io.Writer, kind: ?BlockedKind) std.Io.Writer.Error!void {
    if (kind) |active| {
        try w.print("\x1b]7501;state=blocked:kind={s}\x1b\\", .{active.tag()});
    } else {
        try w.writeAll("\x1b]7501;state=clear\x1b\\");
    }
}
/// True when `token` is a non-empty safe printable ASCII OSC 7577 token without `;` or controls.
pub fn valid_resume_token(token: []const u8) bool {
    if (token.len == 0 or token.len > OSC7577_TOKEN_BYTES_MAX) return false;
    for (token) |byte| {
        if (byte <= 0x20 or byte >= 0x7f or byte == ';') return false;
    }
    return true;
}

/// OSC 7577: Program Resume Protocol suspend/resume handoff sequence.
pub fn resume_sequence(
    w: *std.Io.Writer,
    token: []const u8,
    action: ResumeAction,
) std.Io.Writer.Error!void {
    assert(valid_resume_token(token));
    try w.print("\x1b]7577;{s};{s}\x1b\\", .{ token, action.tag() });
}

/// Clones `base` without `OSC7577_TOKEN` so child processes cannot spoof terminal resume handoffs.
pub fn child_env_without_resume_token(
    gpa: std.mem.Allocator,
    base: *const std.process.Environ.Map,
) error{OutOfMemory}!std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    var it = base.iterator();
    while (it.next()) |kv| {
        if (std.mem.eql(u8, kv.key_ptr.*, OSC7577_ENV)) continue;
        try env.put(kv.key_ptr.*, kv.value_ptr.*);
    }
    return env;
}

/// Returns the `wl-copy --type text/plain` command when running under a Wayland session.
pub fn wayland_clipboard_argv(wayland_display: ?[]const u8) ?[]const []const u8 {
    const display = wayland_display orelse return null;
    if (display.len == 0) return null;
    return &WL_COPY_ARGV;
}

/// Best-effort Wayland clipboard copy via `wl-copy --type text/plain` with `OSC7577_TOKEN`
/// stripped from the child environment. Silently ignored if not on Wayland or `wl-copy` is absent.
pub fn clipboard_copy_wayland(
    io: std.Io,
    gpa: std.mem.Allocator,
    base_env: *const std.process.Environ.Map,
    text: []const u8,
) void {
    const argv = wayland_clipboard_argv(base_env.get("WAYLAND_DISPLAY")) orelse return;
    var child_env = child_env_without_resume_token(gpa, base_env) catch return;
    defer child_env.deinit();
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .ignore,
        .environ_map = &child_env,
    }) catch return;
    if (child.stdin) |stdin| {
        stdin.writeStreamingAll(io, text) catch |err| std.log.debug("wl-copy write: {t}", .{err});
        stdin.close(io);
        child.stdin = null;
    }
    _ = child.wait(io) catch |err| std.log.debug("wl-copy wait: {t}", .{err});
}

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    front: Buffer,
    back: Buffer,
    event_list: event.EventList = .empty,
    output: std.Io.Writer.Allocating,
    terminal: ?tty.Tty = null,
    parser: input.Parser,
    /// How the terminal draws images, from its answers to the probe.
    image_protocol: graphics.Protocol = .none,
    /// The answers to the probe; those that come late (a slow link) still count for the images.
    probe_report: ProbeReport = .{},
    cell_pixels: graphics.CellPixels = .{},
    /// Erase the screen in the next frame and draw it whole: the first frame and a resize.
    clear_next: bool = true,
    /// The terminal is gone (its read gave the end): the loop ends, and `wait` returns at once.
    input_ended: bool = false,
    /// The window title as `title_text` gave it; `title_len` 0: no title yet.
    title: [TITLE_BYTES_MAX]u8 = undefined,
    title_len: u16 = 0,
    /// The terminal shows the OSC 9;4 busy progress.
    progress_shown: bool = false,
    /// The OSC 7501 blocked kind currently reported to the terminal.
    blocked_shown: ?BlockedKind = null,
    /// Validated OSC 7577 resume token from the parent terminal, if any.
    resume_token: [OSC7577_TOKEN_BYTES_MAX]u8 = undefined,
    resume_token_len: u16 = 0,

    pub fn init(r: *Renderer, gpa: std.mem.Allocator, io: std.Io, cols: u16, rows: u16, options: Options) error{OutOfMemory}!void {
        var front: Buffer = try .init(gpa, cols, rows);
        errdefer front.deinit(gpa);
        var back: Buffer = try .init(gpa, cols, rows);
        errdefer back.deinit(gpa);
        r.* = .{
            .gpa = gpa,
            .io = io,
            .options = options,
            .front = front,
            .back = back,
            .output = .init(gpa),
            .parser = .init(),
        };
    }

    pub fn deinit(r: *Renderer) void {
        // Clear terminal-scoped status indicators before closing the device.
        r.blocked_set(null);
        r.emit_resume(.clear);
        r.progress_set(false);
        if (r.terminal) |*terminal| terminal.close();
        r.parser.deinit(r.gpa);
        r.output.deinit();
        r.event_list.deinit(r.gpa);
        r.back.deinit(r.gpa);
        r.front.deinit(r.gpa);
        r.* = undefined;
    }

    /// Open the terminal device and take its size. `deinit` closes it.
    pub fn open_terminal(r: *Renderer, options: tty.Options) (tty.Error || error{OutOfMemory})!void {
        assert(r.terminal == null);
        r.terminal = @as(tty.Tty, undefined);
        r.terminal.?.open(options) catch |err| {
            r.terminal = null;
            return err;
        };
        const size = try r.terminal.?.size();
        r.cell_pixels = .of(size);
        try r.resize(size.columns, size.rows);
    }

    /// Ask the terminal how it measures text and pick the width method. Keys typed during the
    /// wait stay in the event list.
    pub fn probe(r: *Renderer) WaitError!void {
        const terminal = &(r.terminal orelse return);
        r.parser.expect_cursor_position();
        // The graphics query sends one pixel, which the terminal checks and does not keep.
        const graphics_query = std.fmt.comptimePrint(
            "\x1b_Gi={d},s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\",
            .{input.GRAPHICS_QUERY_ID},
        );
        const probe_seq = "\x1b[H\x1b]66;w=1; \x1b\\\x1b[6n\x1b[?2027$p" ++ graphics_query ++
            "\x1b[>0q\x1b[c";
        terminal.write(probe_seq) catch |err| switch (err) {
            error.TerminalLost => {
                r.input_ended = true;
                return;
            },
            else => return err,
        };
        terminal.flush() catch |err| switch (err) {
            error.TerminalLost => {
                r.input_ended = true;
                return;
            },
            else => return err,
        };
        const report = &r.probe_report;
        const deadline = r.clock_ms() + PROBE_WAIT_MS;
        for (0..PROBE_WAITS_MAX) |_| {
            const now = r.clock_ms();
            if (now >= deadline) break;
            const ready = terminal.wait(@intCast(deadline - now), &.{}) catch |err| switch (err) {
                error.TerminalLost => {
                    r.input_ended = true;
                    return;
                },
                else => return err,
            };
            if (ready.hangup) {
                r.input_ended = true;
                return;
            }
            if (ready.input) try r.read_input();
            if (r.input_ended) break;
            if (ready.resize) r.take_size() catch |err| switch (err) {
                error.TerminalLost => {
                    r.input_ended = true;
                    return;
                },
                else => return err,
            };
            for (r.parser.take_replies()) |reply| report.add(reply);
            if (report.done) break;
        }
        r.options.method = report.method();
        r.image_protocol = graphics.protocol_of(report.kitty_graphics, report.terminal);
        if (report.method() == .grapheme_cluster and report.mode_2027 == 2) {
            terminal.grapheme_clusters_on() catch |err| switch (err) {
                error.TerminalLost => {
                    r.input_ended = true;
                    return;
                },
                else => return err,
            };
        }
        // The probe printed a space at the home cell.
        r.clear_next = true;
    }

    /// A new size: both buffers become blank and the next frame draws the whole screen.
    pub fn resize(r: *Renderer, cols: u16, rows: u16) error{OutOfMemory}!void {
        const width = @min(cols, cells.COLS_MAX);
        const height = @min(rows, cells.ROWS_MAX);
        if (width == r.front.cols and height == r.front.rows) return;
        try r.front.resize(r.gpa, width, height);
        try r.back.resize(r.gpa, width, height);
        r.clear_next = true;
    }

    fn clock_ms(r: *const Renderer) i64 {
        return std.Io.Timestamp.now(r.io, .awake).toMilliseconds();
    }

    pub fn now_ms(r: *const Renderer) u64 {
        return @intCast(@max(r.clock_ms(), 0));
    }

    pub fn events(r: *const Renderer) *const event.EventList {
        return &r.event_list;
    }

    fn take_size(r: *Renderer) WaitError!void {
        const terminal = &r.terminal.?;
        const size = try terminal.size();
        r.cell_pixels = .of(size);
        try r.resize(size.columns, size.rows);
        try r.event_list.append(r.gpa, .{ .resize = .{
            .width = @floatFromInt(r.front.cols),
            .height = @floatFromInt(r.front.rows),
        } });
    }

    fn read_input(r: *Renderer) WaitError!void {
        const terminal = &r.terminal.?;
        var buffer: [READ_BYTES_MAX]u8 = undefined;
        const count = (try terminal.read(&buffer)) orelse {
            r.input_ended = true;
            return;
        };
        try r.parser.feed(r.gpa, buffer[0..count], r.clock_ms(), &r.event_list);
    }

    /// Wait for input, a resize, one of `handles` (file descriptors, at most
    /// `tty.HANDLES_MAX`) or the timeout (null: none). Input comes first: with events in the
    /// list it returns `.input` also when a handle is ready, so a caller reads its handles
    /// after each wake. Off screen, or after the terminal is gone, it returns at once.
    pub fn wait(r: *Renderer, timeout_ms: ?u32, handles: []const u32) WaitError!Wake {
        const terminal = &(r.terminal orelse return .timeout);
        if (r.input_ended or tty.is_terminal_lost()) {
            r.input_ended = true;
            return .timeout;
        }
        if (handles.len > tty.HANDLES_MAX) return error.TooManyHandles;
        var fds: [tty.HANDLES_MAX]std.posix.fd_t = undefined;
        for (handles, 0..) |handle, index| fds[index] = @intCast(handle);
        var timeout = timeout_ms;
        if (r.parser.deadline_ms()) |deadline| {
            const until: u32 = @intCast(std.math.clamp(deadline - r.clock_ms(), 0, std.math.maxInt(u32)));
            timeout = if (timeout) |limit| @min(limit, until) else until;
        }
        const ready = terminal.wait(timeout, fds[0..handles.len]) catch |err| switch (err) {
            error.TerminalLost => {
                r.input_ended = true;
                return .timeout;
            },
            else => return err,
        };
        if (ready.hangup) {
            r.input_ended = true;
            return .timeout;
        }
        if (ready.input) try r.read_input();
        if (r.input_ended) return .timeout;
        if (ready.resize) r.take_size() catch |err| switch (err) {
            error.TerminalLost => {
                r.input_ended = true;
                return .timeout;
            },
            else => return err,
        };
        try r.parser.flush(r.gpa, r.clock_ms(), &r.event_list);
        for (r.parser.take_replies()) |reply| r.probe_report.add(reply);
        const report = r.probe_report;
        r.image_protocol = graphics.protocol_of(report.kitty_graphics, report.terminal);
        if (r.event_list.events.items.len > 0) return .input;
        if (ready.handles != 0) return .{ .handle = @ctz(ready.handles) };
        return .timeout;
    }

    /// Ctrl+Z: give the terminal back to the shell and stop. After SIGCONT the next frame
    /// draws the whole screen.
    pub fn stop(r: *Renderer) void {
        if (r.terminal == null) return;
        r.emit_resume(.@"suspend");
        tty.stop_process();
        r.emit_resume(.@"resume");
        r.clear_next = true;
    }
    /// Remove the Ctrl+Z keys from the events; true when there was one.
    pub fn take_stop(r: *Renderer) bool {
        const list = &r.event_list.events;
        var kept: usize = 0;
        for (list.items) |item| {
            if (is_stop(item.data)) continue;
            list.items[kept] = item;
            kept += 1;
        }
        const found = kept < list.items.len;
        list.shrinkRetainingCapacity(kept);
        return found;
    }

    /// OSC 52 to the terminal, at once: the frame may write nothing. A text over
    /// `CLIPBOARD_BYTES_MAX` bytes does not go out.
    pub fn clipboard_set(r: *Renderer, text: []const u8) void {
        const terminal = &(r.terminal orelse return);
        if (text.len > CLIPBOARD_BYTES_MAX) return;
        r.output.clearRetainingCapacity();
        clipboard_sequence(&r.output.writer, text) catch return;
        terminal.write(r.output.written()) catch return;
        terminal.flush() catch return;
    }

    /// OSC 0 with the text of `title_text`, at once, when it changed.
    pub fn title_set(r: *Renderer, text: []const u8) void {
        var buffer: [TITLE_BYTES_MAX]u8 = undefined;
        const title = title_text(&buffer, text);
        assert(title.len <= r.title.len);
        if (std.mem.eql(u8, title, r.title[0..r.title_len])) return;
        @memcpy(r.title[0..title.len], title);
        r.title_len = @intCast(title.len);
        r.write_osc(&.{ "\x1b]0;", title, "\x1b\\" });
    }

    /// BEL, then OSC 9 with the text of `title_text`: the terminal tells the user.
    pub fn notify(r: *Renderer, text: []const u8) void {
        var buffer: [TITLE_BYTES_MAX]u8 = undefined;
        r.write_osc(&.{ "\x07\x1b]9;", title_text(&buffer, text), "\x1b\\" });
    }

    /// OSC 9;4: the busy progress (state 3, no percent) while `busy`, cleared (state 0) after.
    pub fn progress_set(r: *Renderer, busy: bool) void {
        if (busy == r.progress_shown) return;
        r.progress_shown = busy;
        r.write_osc(&.{if (busy) "\x1b]9;4;3\x1b\\" else "\x1b]9;4;0\x1b\\"});
    }

    /// OSC 7501: notify terminal wrappers when entering or clearing a user-input blocked state.
    pub fn blocked_set(r: *Renderer, kind: ?BlockedKind) void {
        if (kind == r.blocked_shown) return;
        r.blocked_shown = kind;
        if (!r.options.osc_status or r.options.depth == .none) return;
        var buffer: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        blocked_sequence(&w, kind) catch return;
        r.write_osc(&.{w.buffered()});
    }

    /// Store a validated OSC 7577 resume token from the parent terminal environment.
    pub fn set_resume_token(r: *Renderer, token: ?[]const u8) void {
        r.resume_token_len = 0;
        const value = token orelse return;
        if (!valid_resume_token(value)) return;
        @memcpy(r.resume_token[0..value.len], value);
        r.resume_token_len = @intCast(value.len);
    }

    /// Emit an OSC 7577 suspend/resume/clear handoff sequence when a valid token is active.
    pub fn emit_resume(r: *Renderer, action: ResumeAction) void {
        if (r.resume_token_len == 0) return;
        var buffer: [OSC7577_TOKEN_BYTES_MAX + 32]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        resume_sequence(&w, r.resume_token[0..r.resume_token_len], action) catch return;
        r.write_osc(&.{w.buffered()});
    }

    /// Writes `parts` at once: the frame may write nothing. A failed write drops them, as a
    /// terminal that does not know a sequence drops it.
    fn write_osc(r: *Renderer, parts: []const []const u8) void {
        const terminal = &(r.terminal orelse return);
        r.output.clearRetainingCapacity();
        for (parts) |part| r.output.writer.writeAll(part) catch return;
        terminal.write(r.output.written()) catch return;
        terminal.flush() catch return;
    }
};

/// The OSC 0 title and the OSC 9 text: C0 and C1 controls and DEL go (so no title text ends
/// the sequence or moves the cursor), and bytes past `TITLE_BYTES_MAX` go at a codepoint
/// boundary.
pub fn title_text(buffer: *[TITLE_BYTES_MAX]u8, text: []const u8) []const u8 {
    var len: usize = 0;
    var at: usize = 0;
    // Each round moves on at least one byte.
    while (at < text.len) {
        const size = std.unicode.utf8ByteSequenceLength(text[at]) catch {
            at += 1;
            continue;
        };
        if (at + size > text.len) break;
        const sequence = text[at..][0..size];
        const codepoint = std.unicode.utf8Decode(sequence) catch {
            at += 1;
            continue;
        };
        at += size;
        if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f)) continue;
        if (len + size > buffer.len) break;
        @memcpy(buffer[len..][0..size], sequence);
        len += size;
    }
    return buffer[0..len];
}

test "tui title: the title drops control bytes and cuts at a codepoint boundary" {
    var buffer: [TITLE_BYTES_MAX]u8 = undefined;
    // ESC, BEL, a new line and DEL go: no title text ends the OSC sequence.
    try std.testing.expectEqualStrings("a]2;xbc", title_text(&buffer, "a\x1b]2;x\x07b\nc\x7f"));
    const a: [TITLE_BYTES_MAX - 1]u8 = @splat('a');
    // "é" has 2 bytes and 1 byte is left: it goes whole.
    try std.testing.expectEqualStrings(&a, title_text(&buffer, a ++ "é"));
    try std.testing.expectEqualStrings(a ++ "b", title_text(&buffer, a ++ "bc"));
    const b: [TITLE_BYTES_MAX - 2]u8 = @splat('a');
    try std.testing.expectEqualStrings(b ++ "é", title_text(&buffer, b ++ "éz"));
    // C1 controls go, as a codepoint and as a raw byte (8-bit ST is 0x9c); so does a byte that
    // is not UTF-8. A no-break space (U+00A0) stays.
    const dirty = "a\u{9c}b\x9c\xff\u{a0}c\xc3";
    try std.testing.expectEqualStrings("ab\u{a0}c", title_text(&buffer, dirty));
}

test "tui clipboard: golden bytes of OSC 52, in base64 with ST" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try clipboard_sequence(&w, "hello");
    try std.testing.expectEqualStrings("\x1b]52;c;aGVsbG8=\x1b\\", w.buffered());
    w = .fixed(&buffer);
    try clipboard_sequence(&w, "é\n\x1b");
    try std.testing.expectEqualStrings("\x1b]52;c;w6kKGw==\x1b\\", w.buffered());
    w = .fixed(&buffer);
    try clipboard_sequence(&w, "");
    try std.testing.expectEqualStrings("\x1b]52;c;\x1b\\", w.buffered());
}

test "tui stop: Ctrl+Z leaves the events, the other keys stay" {
    const gpa = std.testing.allocator;
    var r: Renderer = undefined;
    try r.init(gpa, std.testing.io, 10, 2, .{});
    defer r.deinit();
    const ctrl: event.Modifiers = .{ .ctrl = true };
    const ctrl_alt: event.Modifiers = .{ .ctrl = true, .alt = true };
    const ctrl_z: event.Data = .{
        .key = .{ .code = .codepoint, .codepoint = 'z', .mods = ctrl },
    };
    const z: event.Data = .{ .key = .{ .code = .codepoint, .codepoint = 'z' } };
    try std.testing.expect(!r.take_stop());
    try r.event_list.append(gpa, z);
    try r.event_list.append(gpa, ctrl_z);
    try r.event_list.append(gpa, z);
    try std.testing.expect(r.take_stop());
    try std.testing.expectEqual(2, r.event_list.events.items.len);
    try std.testing.expect(!is_stop(r.event_list.events.items[0].data));
    try std.testing.expect(!is_stop(r.event_list.events.items[1].data));
    // Ctrl+Alt+Z is not a stop. Off screen, stop does nothing.
    const ctrl_alt_z: event.Data = .{
        .key = .{ .code = .codepoint, .codepoint = 'z', .mods = ctrl_alt },
    };
    try std.testing.expect(!is_stop(ctrl_alt_z));
    r.stop();
}

test "tui osc 7501: blocked sequence encoding and environment guards" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try blocked_sequence(&w, .permission);
    try std.testing.expectEqualStrings(
        "\x1b]7501;state=blocked:kind=permission\x1b\\",
        w.buffered(),
    );
    w = .fixed(&buffer);
    try blocked_sequence(&w, .question);
    try std.testing.expectEqualStrings("\x1b]7501;state=blocked:kind=question\x1b\\", w.buffered());

    w = .fixed(&buffer);
    try blocked_sequence(&w, .login);
    try std.testing.expectEqualStrings("\x1b]7501;state=blocked:kind=auth\x1b\\", w.buffered());

    w = .fixed(&buffer);
    try blocked_sequence(&w, null);
    try std.testing.expectEqualStrings("\x1b]7501;state=clear\x1b\\", w.buffered());
    try std.testing.expect(!osc_status_enabled("1", "xterm-256color"));
    try std.testing.expect(!osc_status_enabled(null, "dumb"));

    // Non-TTY renderer tracks state cleanly without crashing.
    var r: Renderer = undefined;
    try r.init(std.testing.allocator, std.testing.io, 10, 2, .{ .osc_status = true });
    defer r.deinit();
    r.blocked_set(.permission);
    try std.testing.expectEqual(@as(?BlockedKind, .permission), r.blocked_shown);
    r.blocked_set(.question);
    try std.testing.expectEqual(@as(?BlockedKind, .question), r.blocked_shown);
    r.blocked_set(null);
    try std.testing.expectEqual(@as(?BlockedKind, null), r.blocked_shown);
}

test "tui osc 7577: resume sequence validation and child env token stripping" {
    try std.testing.expect(valid_resume_token("tok_abc-123"));
    try std.testing.expect(!valid_resume_token(""));
    try std.testing.expect(!valid_resume_token("bad;token"));
    try std.testing.expect(!valid_resume_token("bad\x1btoken"));
    try std.testing.expect(!valid_resume_token("bad token"));

    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try resume_sequence(&w, "tok-42", .@"suspend");
    try std.testing.expectEqualStrings("\x1b]7577;tok-42;suspend\x1b\\", w.buffered());

    w = .fixed(&buffer);
    try resume_sequence(&w, "tok-42", .@"resume");
    try std.testing.expectEqualStrings("\x1b]7577;tok-42;resume\x1b\\", w.buffered());

    w = .fixed(&buffer);
    try resume_sequence(&w, "tok-42", .clear);
    try std.testing.expectEqualStrings("\x1b]7577;tok-42;clear\x1b\\", w.buffered());

    const gpa = std.testing.allocator;
    var base: std.process.Environ.Map = .init(gpa);
    defer base.deinit();
    try base.put("HOME", "/home/user");
    try base.put(OSC7577_ENV, "secret-resume-token");
    try base.put("WAYLAND_DISPLAY", "wayland-0");

    var stripped = try child_env_without_resume_token(gpa, &base);
    defer stripped.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), stripped.get(OSC7577_ENV));
    try std.testing.expectEqualStrings("/home/user", stripped.get("HOME").?);
    try std.testing.expectEqualStrings("wayland-0", stripped.get("WAYLAND_DISPLAY").?);
}

test "tui clipboard: Wayland wl-copy passes --type text/plain" {
    try std.testing.expectEqual(@as(?[]const []const u8, null), wayland_clipboard_argv(null));
    try std.testing.expectEqual(@as(?[]const []const u8, null), wayland_clipboard_argv(""));
    const argv = wayland_clipboard_argv("wayland-0").?;
    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("wl-copy", argv[0]);
    try std.testing.expectEqualStrings("--type", argv[1]);
    try std.testing.expectEqualStrings("text/plain", argv[2]);
}
