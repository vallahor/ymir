//! The TUI renderer: the ymui renderer contract on a terminal (14-tui sections 5.6 and 7). A
//! frame paints the render commands into the back buffer, writes the diff against the front
//! buffer and the caret into one output with one flush, and swaps the buffers. Without a
//! terminal it draws off screen: the tests and the bench read `output`.

const std = @import("std");
const ymui = @import("ymui");
const cells = @import("cells.zig");
const diff = @import("diff.zig");
const paint = @import("paint.zig");
const tty = @import("tty.zig");
const input = @import("input.zig");

const assert = std.debug.assert;
const Buffer = cells.Buffer;
const Frame = ymui.Frame;
const Caret = ymui.command.Caret;
const CaretShape = ymui.command.CaretShape;
const Wake = ymui.renderer.Wake;

/// One read per wake: the device blocks, so a second read could wait. The rest of the bytes
/// wake the next wait.
const READ_BYTES_MAX = 4096;
/// The capability probe waits this long for the DA1 reply.
pub const PROBE_WAIT_MS: i64 = 100;
const PROBE_WAITS_MAX = 32;
/// A frame that asks for the next one gets it after this interval: at most 60 frames a second.
pub const FRAME_INTERVAL_MS: u64 = 16;
/// The longest window title, in bytes.
pub const TITLE_BYTES_MAX = 256;
/// The longest text one OSC 52 copy takes: 87 384 bytes in base64. A longer copy does not go
/// out, because a cut copy would paste a part of the text with no sign.
pub const CLIPBOARD_BYTES_MAX = 64 << 10;

pub const Options = struct {
    depth: diff.Depth = .truecolor,
    paint: paint.Options = .{},
};

/// The cost of the last frame (14-tui section 9).
pub const FrameStats = struct {
    bytes: u32 = 0,
    cells: u32 = 0,
    paint_ns: u64 = 0,
    diff_ns: u64 = 0,
};

pub const Cursor = struct { x: u16, y: u16, shape: CaretShape };

pub const WaitError = tty.Error || input.Error;

/// DECSCUSR, the steady shapes.
fn shape_code(shape: CaretShape) u8 {
    return switch (shape) {
        .block => 2,
        .underline => 4,
        .bar => 6,
    };
}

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

/// When the loop draws: after an event, when the frame's timer is due, or after the frame
/// interval when the frame asked for the next one. Else it waits with no limit.
pub const Schedule = struct {
    wake_at_ms: ?u64 = null,
    input: bool = false,

    pub fn after_frame(frame: *const Frame, now_ms: u64) Schedule {
        var wake_at_ms = frame.wake_at_ms;
        if (frame.refresh != null) {
            const next = now_ms + FRAME_INTERVAL_MS;
            wake_at_ms = if (wake_at_ms) |at| @min(at, next) else next;
        }
        return .{ .wake_at_ms = wake_at_ms };
    }

    pub fn due(schedule: Schedule, now_ms: u64) bool {
        if (schedule.input) return true;
        const at = schedule.wake_at_ms orelse return false;
        return now_ms >= at;
    }

    /// The wait before the next check; null: until an event.
    pub fn timeout_ms(schedule: Schedule, now_ms: u64) ?u32 {
        const at = schedule.wake_at_ms orelse return null;
        if (at <= now_ms) return 0;
        return @intCast(@min(at - now_ms, std.math.maxInt(u32)));
    }
};

/// Ctrl+C ends the frame loop; the app does not get it.
pub fn is_quit(data: ymui.event.Data) bool {
    const key = switch (data) {
        .key => |key| key,
        else => return false,
    };
    if (key.code != .codepoint) return false;
    return key.codepoint == 'c' and key.mods.ctrl and !key.mods.alt and !key.mods.super;
}

/// Ctrl+Z stops the process (14-tui section 5.2); the app does not get it.
pub fn is_stop(data: ymui.event.Data) bool {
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
    event_list: ymui.EventList = .empty,
    output: std.Io.Writer.Allocating,
    terminal: ?tty.Tty = null,
    parser: input.Parser,
    /// Erase the screen in the next frame and draw it whole: the first frame and a resize.
    clear_next: bool = true,
    /// The cursor as the terminal shows it; null: hidden.
    cursor: ?Cursor = null,
    /// The last DECSCUSR shape written.
    shape: ?CaretShape = null,
    last: FrameStats = .{},
    /// The terminal is gone (its read gave the end): the loop ends, and `wait` returns at once.
    input_ended: bool = false,
    /// The window title as `title_text` gave it; `title_len` 0: no title yet.
    title: [TITLE_BYTES_MAX]u8 = undefined,
    title_len: u16 = 0,
    /// The title changed since the frame that wrote it last.
    title_changed: bool = false,

    pub const support_mouse = true;
    pub const support_hover = true;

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

    /// Ask the terminal how it measures text (14-tui 5.5) and pick the width method. Keys
    /// typed during the wait stay in the event list.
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
            if (ready.resize) try r.take_size();
            if (ready.input) try r.read_input();
            for (r.parser.take_replies()) |reply| report.add(reply);
            if (report.done or r.input_ended) break;
        }
        r.options.paint.method = report.method();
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

    pub fn metrics(r: *const Renderer) ymui.Metrics {
        return .cells(r.front.cols, r.front.rows);
    }

    /// The width in cells by the width method; one line. The role does not change the width.
    pub fn measure_text(r: *const Renderer, _: ymui.metrics.TextRole, text: []const u8) ymui.metrics.Size {
        var segmenter: cells.Segmenter = .{ .text = text, .method = r.options.paint.method };
        var width: u32 = 0;
        // Each grapheme takes at least one byte.
        for (0..text.len) |_| {
            const grapheme = segmenter.next() orelse break;
            width += grapheme.width;
        }
        return .{ .width = @floatFromInt(width), .height = 1 };
    }

    pub fn begin_frame(r: *Renderer) error{}!void {
        r.back.clear();
    }

    pub fn end_frame(r: *Renderer, frame: *const Frame) (std.Io.Writer.Error || tty.Error)!void {
        const started = std.Io.Timestamp.now(r.io, .awake);
        paint.paint(frame, &r.back, r.options.paint);
        const painted = std.Io.Timestamp.now(r.io, .awake);
        r.output.clearRetainingCapacity();
        const w = &r.output.writer;
        try w.writeAll(diff.SYNC_BEGIN);
        const body = w.end;
        const stats = try diff.diff(&r.front, &r.back, w, .{
            .depth = r.options.depth,
            .method = r.options.paint.method,
            .clear = r.clear_next,
            .sync = false,
        });
        try r.write_caret(w, frame.extras.caret, w.end > body);
        // A screen drawn whole (the first frame, a resize) also writes the title again.
        if (r.title_len > 0 and (r.title_changed or r.clear_next)) {
            try w.writeAll("\x1b]2;");
            try w.writeAll(r.title[0..r.title_len]);
            try w.writeAll("\x1b\\");
        }
        r.title_changed = false;
        if (w.end == body) {
            w.end = 0;
        } else {
            try w.writeAll(diff.SYNC_END);
        }
        const diffed = std.Io.Timestamp.now(r.io, .awake);
        std.mem.swap(Buffer, &r.front, &r.back);
        r.clear_next = false;
        if (r.terminal != null and !tty.active()) {
            // A background job after Ctrl+Z: the shell has the terminal. The frame after
            // `fg` draws the whole screen.
            r.clear_next = true;
            r.cursor = null;
            r.shape = null;
            w.end = 0;
        }
        r.event_list.clear();
        r.last = .{
            .bytes = @intCast(w.end),
            .cells = stats.cells,
            .paint_ns = @intCast(@max(started.durationTo(painted).toNanoseconds(), 0)),
            .diff_ns = @intCast(@max(painted.durationTo(diffed).toNanoseconds(), 0)),
        };
        if (r.terminal) |*terminal| {
            if (w.end > 0) {
                try terminal.write(r.output.written());
                try terminal.flush();
            }
        }
    }

    /// The cell of a caret, or null when it is off the screen.
    fn cursor_of(r: *const Renderer, caret: Caret) ?Cursor {
        const rect = ymui.cells.round_edges(caret.box);
        if (rect.x < 0 or rect.y < 0) return null;
        if (rect.x >= r.front.cols or rect.y >= r.front.rows) return null;
        return .{ .x = @intCast(rect.x), .y = @intCast(rect.y), .shape = caret.shape };
    }

    /// The terminal cursor at the caret (so an IME opens there), with its shape; hidden
    /// without a caret. `moved`: the diff moved the cursor.
    fn write_caret(r: *Renderer, w: *std.Io.Writer, caret: ?Caret, moved: bool) std.Io.Writer.Error!void {
        const target = if (caret) |item| r.cursor_of(item) else null;
        const next = target orelse {
            if (r.cursor != null) try w.writeAll("\x1b[?25l");
            r.cursor = null;
            return;
        };
        const shown = r.cursor;
        const same_place = if (shown) |cursor| cursor.x == next.x and cursor.y == next.y else false;
        if (moved or !same_place) try w.print("\x1b[{d};{d}H", .{ next.y + 1, next.x + 1 });
        if (r.shape != next.shape) {
            try w.print("\x1b[{d} q", .{shape_code(next.shape)});
            r.shape = next.shape;
        }
        if (shown == null) try w.writeAll("\x1b[?25h");
        r.cursor = next;
    }

    pub fn events(r: *const Renderer) *const ymui.EventList {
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
        if (ready.resize) try r.take_size();
        if (ready.input) try r.read_input();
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
        r.cursor = null;
        r.shape = null;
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
        // `end_frame` empties the output next, so the copy may use it.
        r.output.clearRetainingCapacity();
        clipboard_sequence(&r.output.writer, text) catch return;
        terminal.write(r.output.written()) catch return;
        terminal.flush() catch return;
    }

    /// Keeps the text of `title_text`; the next `end_frame` writes it as OSC 2 when it
    /// changed. The terminal pops the old title at the end.
    pub fn title_set(r: *Renderer, text: []const u8) void {
        var buffer: [TITLE_BYTES_MAX]u8 = undefined;
        const title = title_text(&buffer, text);
        assert(title.len <= r.title.len);
        if (std.mem.eql(u8, title, r.title[0..r.title_len])) return;
        @memcpy(r.title[0..title.len], title);
        r.title_len = @intCast(title.len);
        r.title_changed = true;
    }
};

/// The title that OSC 2 gets: valid UTF-8 with no control (C0, DEL and C1, also as a raw byte),
/// at most TITLE_BYTES_MAX bytes, and a cut never splits a codepoint. A byte that is not
/// valid UTF-8 goes.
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

/// The frame loop: draw, wait, and draw again only when an event came or a timer is due. It
/// runs until Ctrl+C or the end of the terminal.
pub fn run(r: *Renderer, ctx: *ymui.Context, app: anytype) !void {
    var schedule: Schedule = .{ .input = true };
    // The program's loop: it ends on Ctrl+C, the end of the terminal or an error.
    while (true) {
        for (r.event_list.events.items) |item| {
            if (is_quit(item.data)) return;
        }
        if (r.input_ended) return;
        if (r.take_stop()) r.stop();
        if (schedule.due(r.now_ms())) {
            const frame = try ymui.renderer.run_frame(ctx, r, app);
            schedule = .after_frame(&frame, r.now_ms());
        }
        const wake = try r.wait(schedule.timeout_ms(r.now_ms()), &.{});
        schedule.input = wake == .input;
    }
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
    const ctrl: ymui.event.Modifiers = .{ .ctrl = true };
    const ctrl_alt: ymui.event.Modifiers = .{ .ctrl = true, .alt = true };
    const ctrl_z: ymui.event.Data = .{
        .key = .{ .code = .codepoint, .codepoint = 'z', .mods = ctrl },
    };
    const z: ymui.event.Data = .{ .key = .{ .code = .codepoint, .codepoint = 'z' } };
    try std.testing.expect(!r.take_stop());
    try r.event_list.append(gpa, z);
    try r.event_list.append(gpa, ctrl_z);
    try r.event_list.append(gpa, z);
    try std.testing.expect(r.take_stop());
    try std.testing.expectEqual(2, r.event_list.events.items.len);
    try std.testing.expect(!is_stop(r.event_list.events.items[0].data));
    try std.testing.expect(!is_stop(r.event_list.events.items[1].data));
    // Ctrl+Alt+Z is not a stop. Off screen, stop does nothing.
    const ctrl_alt_z: ymui.event.Data = .{
        .key = .{ .code = .codepoint, .codepoint = 'z', .mods = ctrl_alt },
    };
    try std.testing.expect(!is_stop(ctrl_alt_z));
    r.stop();
}
