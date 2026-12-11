//! The TUI renderer: terminal lifecycle, capability probe, resize handling, event polling,
//! clipboard/title sequences, and Ctrl+Z/Ctrl+C helpers.

const std = @import("std");
const cells = @import("cells.zig");
const diff = @import("diff.zig");
const event = @import("event.zig");
const tty = @import("tty.zig");
const input = @import("input.zig");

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

pub const Options = struct {
    depth: diff.Depth = .truecolor,
    method: cells.WidthMethod = .wcwidth,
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
    /// Erase the screen in the next frame and draw it whole: the first frame and a resize.
    clear_next: bool = true,
    /// The terminal is gone (its read gave the end): the loop ends, and `wait` returns at once.
    input_ended: bool = false,
    /// The window title as `title_text` gave it; `title_len` 0: no title yet.
    title: [TITLE_BYTES_MAX]u8 = undefined,
    title_len: u16 = 0,
    /// The terminal shows the OSC 9;4 busy progress.
    progress_shown: bool = false,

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
        // The progress outlives the program in the terminal tab: clear it first.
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
        try r.resize(size.columns, size.rows);
    }

    /// Ask the terminal how it measures text and pick the width method. Keys typed during the
    /// wait stay in the event list.
    pub fn probe(r: *Renderer) WaitError!void {
        const terminal = &(r.terminal orelse return);
        r.parser.expect_cursor_position();
        try terminal.write("\x1b[H\x1b]66;w=1; \x1b\\\x1b[6n\x1b[?2027$p\x1b[c");
        try terminal.flush();
        var report: ProbeReport = .{};
        const deadline = r.clock_ms() + PROBE_WAIT_MS;
        for (0..PROBE_WAITS_MAX) |_| {
            const now = r.clock_ms();
            if (now >= deadline) break;
            const ready = try terminal.wait(@intCast(deadline - now), &.{});
            if (ready.input) try r.read_input();
            if (r.input_ended) break;
            if (ready.resize) try r.take_size();
            for (r.parser.take_replies()) |reply| report.add(reply);
            if (report.done) break;
        }
        r.options.method = report.method();
        if (report.method() == .grapheme_cluster and report.mode_2027 == 2) try terminal.grapheme_clusters_on();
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
        if (r.input_ended) return .timeout;
        if (handles.len > tty.HANDLES_MAX) return error.TooManyHandles;
        var fds: [tty.HANDLES_MAX]std.posix.fd_t = undefined;
        for (handles, 0..) |handle, index| fds[index] = @intCast(handle);
        var timeout = timeout_ms;
        if (r.parser.deadline_ms()) |deadline| {
            const until: u32 = @intCast(std.math.clamp(deadline - r.clock_ms(), 0, std.math.maxInt(u32)));
            timeout = if (timeout) |limit| @min(limit, until) else until;
        }
        const ready = try terminal.wait(timeout, fds[0..handles.len]);
        if (ready.input) try r.read_input();
        if (r.input_ended) return .timeout;
        if (ready.resize) try r.take_size();
        try r.parser.flush(r.gpa, r.clock_ms(), &r.event_list);
        // Replies outside the probe have no reader yet.
        _ = r.parser.take_replies();
        if (r.event_list.events.items.len > 0) return .input;
        if (ready.handles != 0) return .{ .handle = @ctz(ready.handles) };
        return .timeout;
    }

    /// Ctrl+Z: give the terminal back to the shell and stop. After SIGCONT the next frame
    /// draws the whole screen.
    pub fn stop(r: *Renderer) void {
        if (r.terminal == null) return;
        tty.stop_process();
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
