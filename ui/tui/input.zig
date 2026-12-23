//! The input parser: the bytes a terminal sends, as ui events in byte order.
//!
//! The VT state machine of libghostty-vt reads the escape sequences (CSI, OSC, DCS, APC); this
//! file reads the rest and gives meaning to the sequences: plain bytes and UTF-8, the byte
//! after ESC (Alt and a key, or SS3), the lone ESC wait, the bracketed paste body (the VT
//! parser must not see it), keys, SGR mouse, focus and the replies to capability queries.
//! A sequence cut between two reads waits in the parser state for the next read.

const std = @import("std");
const assert = std.debug.assert;
const vt = @import("vt");
const ev = @import("event.zig");

/// A lone ESC, or ESC and one byte that can start a sequence, waits this long for more bytes;
/// then it is the Esc key, or Alt and that key.
pub const ESC_WAIT_MS: i64 = 25;
/// A longer sequence that stops coming is dropped after this, so the input is never stuck.
pub const SEQUENCE_WAIT_MS: i64 = 500;
/// A CSI longer than this is read to its final byte and dropped.
pub const CSI_BYTES_MAX: u32 = 64;
/// A DCS or APC string longer than this is read to its end and dropped.
pub const STRING_BYTES_MAX: u32 = 4096;
/// A CSI with more parameters is dropped.
pub const CSI_PARAMS_MAX: u32 = 8;
/// The part of a paste that the event keeps; the rest is dropped and the event says so.
pub const PASTE_BYTES_MAX: u32 = 8 << 20;
/// A press of the same button at the same cell within this time adds a click.
pub const CLICK_INTERVAL_MS: i64 = 400;
/// Replies that wait for the caller; more are dropped.
pub const REPLIES_MAX: u32 = 16;

const PASTE_START: u16 = 200;
const PASTE_END = "\x1b[201~";
const REPLACEMENT_CHARACTER: u21 = 0xfffd;

/// An answer of the terminal to a query, not a user event.
pub const Reply = union(enum) {
    /// DA1: every terminal answers it, so its reply ends the capability wait.
    primary_attributes,
    /// DECRPM `CSI ? mode ; state $ y`. State 0: unknown mode, 1: set, 2: reset, 3: always
    /// set, 4: always reset.
    mode_report: ModeReport,
    /// `CSI ? flags u`: the kitty keyboard flags in use.
    kitty_keyboard: u8,
    /// CPR `CSI row ; column R`, 0-based. Only while a request waits (`expect_cursor_position`):
    /// without one, the same bytes are Shift+F3 and the like.
    cursor_position: CursorPosition,
    /// The answer to the kitty graphics query with the id `GRAPHICS_QUERY_ID`: true for `OK`.
    kitty_graphics: bool,
    /// XTVERSION `DCS > | name version ST`.
    terminal: Terminal,
};

/// The terminals that draw images with the iTerm2 protocol; no query of that protocol exists.
pub const Terminal = enum {
    iterm2,
    wezterm,
    other,

    pub fn of(version: []const u8) Terminal {
        if (std.mem.startsWith(u8, version, "iTerm2")) return .iterm2;
        if (std.mem.startsWith(u8, version, "WezTerm")) return .wezterm;
        return .other;
    }
};

/// The image id of the kitty graphics query of the probe.
pub const GRAPHICS_QUERY_ID = 31;
/// The start of a DCS or APC answer that is kept; the rest says nothing that is used.
const ANSWER_BYTES_MAX = 32;

pub const ModeReport = struct { mode: u16, state: u8 };
pub const CursorPosition = struct { row: u16, column: u16 };

pub const Error = ev.Error;

const Click = struct {
    button: ?ev.MouseButton = null,
    x: u16 = 0,
    y: u16 = 0,
    time_ms: i64 = 0,
    count: u8 = 0,
};

pub const Parser = struct {
    vt_parser: vt.Parser,
    /// The bytes of the sequence in the VT parser from its ESC; 0 in the ground state.
    sequence_len: u32 = 0,
    /// The byte after ESC: a sequence that stops after it is Alt and that key.
    sequence_second: u8 = 0,
    /// The ESC in the VT parser ended a string (ST is ESC \), so it is not a key.
    escape_ends_string: bool = false,
    /// ESC O came: the next byte is an SS3 key.
    ss3: bool = false,
    /// ESC came before a non-ASCII byte: the code point gets Alt.
    alt_next: bool = false,
    utf8: [4]u8 = @splat(0),
    utf8_len: u8 = 0,
    utf8_need: u8 = 0,
    pasting: bool = false,
    paste_body: std.ArrayList(u8) = .empty,
    /// The bytes of the paste end marker read so far.
    paste_end_matched: u8 = 0,
    paste_truncated: bool = false,
    last_byte_ms: i64 = 0,
    /// The terminal confirmed the kitty keyboard protocol (flag 1).
    kitty_keyboard: bool = false,
    cursor_position_requests: u8 = 0,
    click: Click = .{},
    replies: [REPLIES_MAX]Reply = undefined,
    replies_len: u32 = 0,
    /// The introducer and the first bytes of the DCS or APC string that is open.
    answer: [ANSWER_BYTES_MAX]u8 = undefined,
    answer_len: u8 = 0,

    pub fn init() Parser {
        return .{ .vt_parser = .init() };
    }

    pub fn deinit(p: *Parser, gpa: std.mem.Allocator) void {
        p.vt_parser.deinit();
        p.paste_body.deinit(gpa);
        p.* = undefined;
    }

    /// Read the bytes of one read of the device, received at `now_ms`.
    pub fn feed(p: *Parser, gpa: std.mem.Allocator, bytes: []const u8, now_ms: i64, events: *ev.EventList) Error!void {
        if (bytes.len > 0) p.last_byte_ms = now_ms;
        var index: usize = 0;
        while (index < bytes.len) {
            if (p.pasting and p.paste_end_matched == 0) {
                // The paste body up to the next ESC in one copy.
                const rest = bytes[index..];
                const text_len = std.mem.findScalar(u8, rest, 0x1b) orelse rest.len;
                if (text_len > 0) {
                    try p.paste_append(gpa, rest[0..text_len]);
                    index += text_len;
                    continue;
                }
            }
            try p.feed_byte(gpa, bytes[index], now_ms, events);
            index += 1;
        }
    }

    /// When `flush` must run if no byte comes before: the end of the ESC wait. Null when
    /// nothing waits.
    pub fn deadline_ms(p: *const Parser) ?i64 {
        if (p.pasting) return null;
        if (p.ss3 or p.utf8_need > 0 or p.vt_parser.state != .ground) {
            const wait = if (p.sequence_len <= 2) ESC_WAIT_MS else SEQUENCE_WAIT_MS;
            return p.last_byte_ms + wait;
        }
        return null;
    }

    /// End what waits once its deadline has passed: a lone ESC is Esc, ESC and one byte is
    /// Alt and that key, an unfinished UTF-8 code point is U+FFFD, a longer sequence is dropped.
    pub fn flush(p: *Parser, gpa: std.mem.Allocator, now_ms: i64, events: *ev.EventList) Error!void {
        const deadline = p.deadline_ms() orelse return;
        if (now_ms < deadline) return;
        if (p.ss3) {
            p.ss3 = false;
            p.sequence_len = 0;
            return p.emit_alt_ascii(gpa, 'O', events);
        }
        if (p.utf8_need > 0) {
            p.utf8_need = 0;
            p.utf8_len = 0;
            return p.emit_code_point(gpa, REPLACEMENT_CHARACTER, events);
        }
        const len = p.sequence_len;
        const second = p.sequence_second;
        const ends_string = p.escape_ends_string;
        p.reset_sequence();
        if (len == 1 and !ends_string) return p.emit_key(gpa, .{ .code = .escape }, "", events);
        if (len == 2) return p.emit_alt_ascii(gpa, second, events);
    }

    /// The caller wrote a cursor position request (CSI 6n): the next `CSI row ; column R`
    /// is its reply.
    pub fn expect_cursor_position(p: *Parser) void {
        p.cursor_position_requests +|= 1;
    }

    /// The replies read since the last call, in order. The slice stays valid until the next
    /// `feed`.
    pub fn take_replies(p: *Parser) []const Reply {
        const len = p.replies_len;
        p.replies_len = 0;
        return p.replies[0..len];
    }

    fn feed_byte(p: *Parser, gpa: std.mem.Allocator, byte: u8, now_ms: i64, events: *ev.EventList) Error!void {
        if (p.pasting) return p.paste_byte(gpa, byte, events);
        if (p.ss3) {
            p.ss3 = false;
            p.sequence_len = 0;
            if (ss3_key(byte)) |code| return p.emit_key(gpa, .{ .code = code }, "", events);
            // Not an SS3 key: ESC O was Alt+O, and the byte stands alone.
            try p.emit_alt_ascii(gpa, 'O', events);
            return p.feed_byte(gpa, byte, now_ms, events);
        }
        if (p.vt_parser.state != .ground) return p.sequence_byte(gpa, byte, now_ms, events);
        if (byte == 0x1b) {
            p.start_escape(false);
            return;
        }
        return p.ground_byte(gpa, byte, events);
    }

    fn start_escape(p: *Parser, ends_string: bool) void {
        p.vt_parser.state = .escape;
        p.sequence_len = 1;
        p.sequence_second = 0;
        p.escape_ends_string = ends_string;
    }

    fn reset_sequence(p: *Parser) void {
        p.vt_parser.state = .ground;
        p.sequence_len = 0;
        p.sequence_second = 0;
        p.escape_ends_string = false;
    }

    /// A byte with no sequence open: ASCII, a control or UTF-8.
    fn ground_byte(p: *Parser, gpa: std.mem.Allocator, byte: u8, events: *ev.EventList) Error!void {
        if (p.utf8_need > 0) {
            if (byte & 0xc0 == 0x80) {
                p.utf8[p.utf8_len] = byte;
                p.utf8_len += 1;
                if (p.utf8_len < p.utf8_need) return;
                const code_point = std.unicode.utf8Decode(p.utf8[0..p.utf8_len]) catch REPLACEMENT_CHARACTER;
                p.utf8_need = 0;
                p.utf8_len = 0;
                return p.emit_code_point(gpa, code_point, events);
            }
            // The code point ended early: it is broken, and this byte starts again.
            p.utf8_need = 0;
            p.utf8_len = 0;
            try p.emit_code_point(gpa, REPLACEMENT_CHARACTER, events);
        }
        if (byte < 0x80) {
            const alt = p.alt_next;
            p.alt_next = false;
            if (alt) return p.emit_alt_ascii(gpa, byte, events);
            return p.emit_ascii(gpa, byte, events);
        }
        const need: u8 = switch (byte) {
            0xc2...0xdf => 2,
            0xe0...0xef => 3,
            0xf0...0xf4 => 4,
            else => 0,
        };
        if (need == 0) return p.emit_code_point(gpa, REPLACEMENT_CHARACTER, events);
        p.utf8[0] = byte;
        p.utf8_len = 1;
        p.utf8_need = need;
    }

    /// A byte while the VT parser holds a sequence.
    fn sequence_byte(p: *Parser, gpa: std.mem.Allocator, byte: u8, now_ms: i64, events: *ev.EventList) Error!void {
        if (p.vt_parser.state == .escape and p.sequence_len == 1) {
            return p.byte_after_escape(gpa, byte, events);
        }
        const state_before = p.vt_parser.state;
        if (p.answer_len > 0 and p.answer_len < ANSWER_BYTES_MAX and byte != 0x1b) {
            p.answer[p.answer_len] = byte;
            p.answer_len += 1;
        }
        p.sequence_len +|= 1;
        if (sequence_limit(state_before)) |limit| {
            if (p.sequence_len > limit) {
                // Too long: read on to its end and drop it.
                p.vt_parser.state = ignore_state(state_before);
            }
        }
        const actions = p.vt_parser.next(byte);
        for (actions) |maybe_action| {
            const action = maybe_action orelse continue;
            switch (action) {
                .csi_dispatch => |sequence| try p.dispatch_csi(gpa, sequence, now_ms, events),
                // `end_answer` reads the DCS and APC answers; an OSC answer and a C0 byte inside
                // a sequence mean nothing here.
                else => {},
            }
        }
        if (p.pasting) {
            p.reset_sequence();
            return;
        }
        switch (p.vt_parser.state) {
            .ground => p.reset_sequence(),
            .escape => p.start_escape(is_string_state(state_before)),
            else => {},
        }
    }

    /// The byte after ESC decides: a key with Alt, SS3, or a sequence for the VT parser.
    fn byte_after_escape(p: *Parser, gpa: std.mem.Allocator, byte: u8, events: *ev.EventList) Error!void {
        const ends_string = p.escape_ends_string;
        if (byte == 0x1b) {
            // ESC ESC: the first one is the Esc key; the second one waits.
            if (!ends_string) try p.emit_key(gpa, .{ .code = .escape }, "", events);
            p.start_escape(false);
            return;
        }
        if (ends_string and byte == '\\') {
            // ST: the end of the string before.
            p.reset_sequence();
            p.end_answer();
            return;
        }
        p.answer_len = 0;
        switch (byte) {
            '[', 'P', ']', 'X', '^', '_' => {
                p.escape_ends_string = false;
                p.sequence_second = byte;
                p.sequence_len = 2;
                if (byte == 'P' or byte == '_') {
                    p.answer[0] = byte;
                    p.answer_len = 1;
                }
                // Entering the sequence dispatches nothing that matters here (APC start).
                _ = p.vt_parser.next(byte);
                return;
            },
            'O' => {
                p.reset_sequence();
                p.ss3 = true;
                p.sequence_len = 2;
                p.sequence_second = 'O';
                return;
            },
            else => {},
        }
        p.reset_sequence();
        if (byte >= 0x80) {
            p.alt_next = !ends_string;
            return p.ground_byte(gpa, byte, events);
        }
        if (ends_string) return p.emit_ascii(gpa, byte, events);
        return p.emit_alt_ascii(gpa, byte, events);
    }

    /// ST came: the answer to a query of the probe, or a string that means nothing here.
    fn end_answer(p: *Parser) void {
        const text = p.answer[0..p.answer_len];
        p.answer_len = 0;
        const graphics_start = std.fmt.comptimePrint("_Gi={d};", .{GRAPHICS_QUERY_ID});
        if (std.mem.startsWith(u8, text, graphics_start)) {
            const status = text[graphics_start.len..];
            p.push_reply(.{ .kitty_graphics = std.mem.eql(u8, status, "OK") });
        } else if (std.mem.startsWith(u8, text, "P>|")) {
            p.push_reply(.{ .terminal = .of(text["P>|".len..]) });
        }
    }

    fn dispatch_csi(p: *Parser, gpa: std.mem.Allocator, c: vt.CSI, now_ms: i64, events: *ev.EventList) Error!void {
        if (c.params.len > CSI_PARAMS_MAX or c.params_sep != 0) return;
        const intermediates = c.intermediates;
        if (intermediates.len == 0) return p.csi_key(gpa, c.final, c.params, events);
        if (intermediates.len == 1 and intermediates[0] == '<') {
            if (c.final == 'M' or c.final == 'm') return p.sgr_mouse(gpa, c.params, c.final == 'M', now_ms, events);
            return;
        }
        if (intermediates.len == 1 and intermediates[0] == '?') {
            switch (c.final) {
                'u' => {
                    const flags: u8 = if (c.params.len > 0) @truncate(c.params[0]) else 0;
                    p.kitty_keyboard = flags & 1 != 0;
                    p.push_reply(.{ .kitty_keyboard = flags });
                },
                'c' => p.push_reply(.primary_attributes),
                else => {},
            }
            return;
        }
        if (intermediates.len == 2 and intermediates[0] == '?' and intermediates[1] == '$') {
            if (c.final == 'y' and c.params.len == 2) {
                p.push_reply(.{ .mode_report = .{ .mode = c.params[0], .state = @truncate(c.params[1]) } });
            }
        }
    }

    /// `CSI ... final` with no private marker: keys, focus, the paste start and CPR.
    fn csi_key(p: *Parser, gpa: std.mem.Allocator, final: u8, params: []const u16, events: *ev.EventList) Error!void {
        const mods = mods_from_param(if (params.len >= 2) params[1] else 1);
        const code: ev.KeyCode = switch (final) {
            'A' => .up,
            'B' => .down,
            'C' => .right,
            'D' => .left,
            'H' => .home,
            'F' => .end,
            'P' => .f1,
            'Q' => .f2,
            'S' => .f4,
            'R' => code: {
                if (params.len == 2 and p.cursor_position_requests > 0) {
                    p.cursor_position_requests -= 1;
                    p.push_reply(.{ .cursor_position = .{ .row = params[0] -| 1, .column = params[1] -| 1 } });
                    return;
                }
                break :code .f3;
            },
            'Z' => return p.emit_key(gpa, .{ .code = .tab, .mods = .{ .shift = true } }, "", events),
            'I' => {
                if (params.len == 0) try events.append(gpa, .focus_gained);
                return;
            },
            'O' => {
                if (params.len == 0) try events.append(gpa, .focus_lost);
                return;
            },
            '~' => code: {
                if (params.len == 0) return;
                if (params[0] == PASTE_START) {
                    p.pasting = true;
                    p.paste_end_matched = 0;
                    p.paste_truncated = false;
                    p.paste_body.clearRetainingCapacity();
                    return;
                }
                // xterm modifyOtherKeys format 2: `CSI 27 ; mods ; keycode ~`.
                if (params[0] == 27 and params.len >= 3) {
                    return p.modify_other_key(gpa, params[2], mods_from_param(params[1]), events);
                }
                break :code tilde_key(params[0]) orelse return;
            },
            'u' => {
                if (params.len == 0) return;
                return p.kitty_key(gpa, params[0], mods, events);
            },
            else => return,
        };
        return p.emit_key(gpa, .{ .code = code, .mods = mods }, "", events);
    }

    /// `CSI code ; mods u`: a key of the kitty keyboard protocol.
    fn kitty_key(p: *Parser, gpa: std.mem.Allocator, code: u16, mods: ev.Modifiers, events: *ev.EventList) Error!void {
        const named: ?ev.KeyCode = switch (code) {
            27 => .escape,
            13, 57414 => .enter,
            9 => .tab,
            8, 127 => .backspace,
            3, 57425 => .delete,
            else => null,
        };
        if (named) |key_code| return p.emit_key(gpa, .{ .code = key_code, .mods = mods }, "", events);
        // The private use area holds the keys that this list does not name (keypad, media,
        // lone modifiers); controls are no keys.
        if (code < 0x20 or code == 0x7f) return;
        if (code >= 0xd800 and code <= 0xdfff) return;
        if (code >= 0xe000 and code <= 0xf8ff) return;
        return p.emit_key(gpa, .{ .code = .codepoint, .codepoint = code, .mods = mods }, "", events);
    }

    /// `CSI 27 ; mods ; keycode ~`: xterm modifyOtherKeys sequence.
    fn modify_other_key(
        p: *Parser,
        gpa: std.mem.Allocator,
        code: u16,
        mods: ev.Modifiers,
        events: *ev.EventList,
    ) Error!void {
        const named: ?ev.KeyCode = switch (code) {
            27 => .escape,
            13 => .enter,
            9 => .tab,
            8, 127 => .backspace,
            3 => .delete,
            else => null,
        };
        if (named) |key_code| {
            return p.emit_key(gpa, .{ .code = key_code, .mods = mods }, "", events);
        }
        if (code < 0x20 or code == 0x7f) return;
        if (code >= 0xd800 and code <= 0xdfff) return;
        if (code >= 0xe000 and code <= 0xf8ff) return;
        const normalized: u21 = if (code >= 'A' and code <= 'Z') code - 'A' + 'a' else code;
        const plain = !mods.ctrl and !mods.alt and !mods.super;
        if (plain and code < 0x80) {
            const byte: u8 = @intCast(code);
            return p.emit_key(
                gpa,
                .{ .code = .codepoint, .codepoint = normalized, .mods = mods },
                (&byte)[0..1],
                events,
            );
        }
        return p.emit_key(
            gpa,
            .{ .code = .codepoint, .codepoint = normalized, .mods = mods },
            "",
            events,
        );
    }
    /// `CSI < b ; x ; y M` (press, motion, wheel) or `m` (release).
    fn sgr_mouse(p: *Parser, gpa: std.mem.Allocator, params: []const u16, press: bool, now_ms: i64, events: *ev.EventList) Error!void {
        if (params.len != 3) return;
        const b = params[0];
        const x = params[1] -| 1;
        const y = params[2] -| 1;
        const mods: ev.Modifiers = .{ .shift = b & 4 != 0, .alt = b & 8 != 0, .ctrl = b & 16 != 0 };
        const position: ev.Point = .{ .x = @floatFromInt(x), .y = @floatFromInt(y) };
        if (b & 64 != 0) {
            if (!press) return;
            const delta: ev.Point = switch (b & 3) {
                0 => .{ .x = 0, .y = -1 },
                1 => .{ .x = 0, .y = 1 },
                2 => .{ .x = -1, .y = 0 },
                else => .{ .x = 1, .y = 0 },
            };
            return events.append(gpa, .{ .wheel = .{ .position = position, .mods = mods, .delta = delta } });
        }
        const button = mouse_button(b);
        if (b & 32 != 0) {
            return events.append(gpa, .{ .motion = .{ .position = position, .mods = mods, .button = button } });
        }
        const pressed = button orelse return;
        var clicks: u8 = 1;
        if (press) {
            const click = p.click;
            const same = click.button == pressed and click.x == x and click.y == y and
                now_ms - click.time_ms <= CLICK_INTERVAL_MS and click.count > 0;
            clicks = if (same) click.count % 3 + 1 else 1;
            p.click = .{ .button = pressed, .x = x, .y = y, .time_ms = now_ms, .count = clicks };
        } else if (p.click.button == pressed) {
            clicks = p.click.count;
        }
        return events.append(gpa, .{ .mouse = .{
            .button = pressed,
            .action = if (press) .press else .release,
            .position = position,
            .mods = mods,
            .clicks = clicks,
        } });
    }

    fn paste_byte(p: *Parser, gpa: std.mem.Allocator, byte: u8, events: *ev.EventList) Error!void {
        if (byte == PASTE_END[p.paste_end_matched]) {
            p.paste_end_matched += 1;
            if (p.paste_end_matched < PASTE_END.len) return;
            return p.paste_finish(gpa, events);
        }
        // The bytes that looked like the end marker are text. Only its first byte is ESC, so
        // a mismatch can only start the marker again at this byte.
        if (p.paste_end_matched > 0) {
            try p.paste_append(gpa, PASTE_END[0..p.paste_end_matched]);
            p.paste_end_matched = 0;
            if (byte == PASTE_END[0]) {
                p.paste_end_matched = 1;
                return;
            }
        }
        try p.paste_append(gpa, &.{byte});
    }

    fn paste_append(p: *Parser, gpa: std.mem.Allocator, bytes: []const u8) Error!void {
        const room = PASTE_BYTES_MAX - p.paste_body.items.len;
        if (bytes.len > room) p.paste_truncated = true;
        try p.paste_body.appendSlice(gpa, bytes[0..@min(bytes.len, room)]);
    }

    fn paste_finish(p: *Parser, gpa: std.mem.Allocator, events: *ev.EventList) Error!void {
        p.pasting = false;
        p.paste_end_matched = 0;
        const span = try events.append_text(gpa, p.paste_body.items);
        try events.append(gpa, .{ .paste = .{ .text = span, .truncated = p.paste_truncated } });
        p.paste_truncated = false;
        // A large paste does not keep its memory.
        if (p.paste_body.capacity > 64 << 10) {
            p.paste_body.clearAndFree(gpa);
        } else {
            p.paste_body.clearRetainingCapacity();
        }
    }

    fn push_reply(p: *Parser, reply: Reply) void {
        if (p.replies_len >= REPLIES_MAX) return;
        p.replies[p.replies_len] = reply;
        p.replies_len += 1;
    }

    fn emit_key(p: *Parser, gpa: std.mem.Allocator, key: ev.Key, text: []const u8, events: *ev.EventList) Error!void {
        _ = p;
        var with_text = key;
        if (text.len > 0) with_text.text = try events.append_text(gpa, text);
        try events.append(gpa, .{ .key = with_text });
    }

    fn emit_ascii(p: *Parser, gpa: std.mem.Allocator, byte: u8, events: *ev.EventList) Error!void {
        assert(byte < 0x80);
        const key = ascii_key(byte);
        const text: []const u8 = if (byte >= 0x20 and byte < 0x7f) (&byte)[0..1] else "";
        return p.emit_key(gpa, key, text, events);
    }

    /// ESC and a byte: the byte's key with Alt. It types no text.
    fn emit_alt_ascii(p: *Parser, gpa: std.mem.Allocator, byte: u8, events: *ev.EventList) Error!void {
        var key = ascii_key(byte);
        key.mods.alt = true;
        return p.emit_key(gpa, key, "", events);
    }

    fn emit_code_point(
        p: *Parser,
        gpa: std.mem.Allocator,
        code_point: u21,
        events: *ev.EventList,
    ) Error!void {
        const alt = p.alt_next;
        p.alt_next = false;
        if (alt) return p.emit_key(gpa, .{ .code = .codepoint, .codepoint = code_point, .mods = .{ .alt = true } }, "", events);
        var buffer: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(code_point, &buffer) catch unreachable;
        return p.emit_key(
            gpa,
            .{ .code = .codepoint, .codepoint = code_point },
            buffer[0..len],
            events,
        );
    }
};

/// The key of one ASCII byte, without text. Controls are Ctrl and a key; an upper case
/// letter is the letter with Shift.
fn ascii_key(byte: u8) ev.Key {
    assert(byte < 0x80);
    return switch (byte) {
        '\r' => .{ .code = .enter },
        '\t' => .{ .code = .tab },
        0x7f => .{ .code = .backspace },
        // Terminals send BS for Ctrl+Backspace.
        0x08 => .{ .code = .backspace, .mods = .{ .ctrl = true } },
        0x1b => .{ .code = .escape },
        0x00 => .{ .code = .codepoint, .codepoint = ' ', .mods = .{ .ctrl = true } },
        0x01...0x07, 0x0a...0x0c, 0x0e...0x1a => .{ .code = .codepoint, .codepoint = 'a' + byte - 1, .mods = .{ .ctrl = true } },
        0x1c...0x1f => .{ .code = .codepoint, .codepoint = "\\]^_"[byte - 0x1c], .mods = .{ .ctrl = true } },
        'A'...'Z' => .{ .code = .codepoint, .codepoint = byte - 'A' + 'a', .mods = .{ .shift = true } },
        else => .{ .code = .codepoint, .codepoint = byte },
    };
}

/// The xterm and kitty modifier parameter: 1 + the bits Shift 1, Alt 2, Ctrl 4, Super 8.
fn mods_from_param(param: u16) ev.Modifiers {
    const bits = param -| 1;
    return .{ .shift = bits & 1 != 0, .alt = bits & 2 != 0, .ctrl = bits & 4 != 0, .super = bits & 8 != 0 };
}

fn ss3_key(byte: u8) ?ev.KeyCode {
    return switch (byte) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'P' => .f1,
        'Q' => .f2,
        'R' => .f3,
        'S' => .f4,
        'M' => .enter,
        else => null,
    };
}

fn tilde_key(number: u16) ?ev.KeyCode {
    return switch (number) {
        1, 7 => .home,
        2 => .insert,
        3 => .delete,
        4, 8 => .end,
        5 => .page_up,
        6 => .page_down,
        11 => .f1,
        12 => .f2,
        13 => .f3,
        14 => .f4,
        15 => .f5,
        17 => .f6,
        18 => .f7,
        19 => .f8,
        20 => .f9,
        21 => .f10,
        23 => .f11,
        24 => .f12,
        else => null,
    };
}

fn mouse_button(b: u16) ?ev.MouseButton {
    if (b & 128 != 0) return switch (b & 3) {
        0 => .back,
        1 => .forward,
        else => null,
    };
    return switch (b & 3) {
        0 => .left,
        1 => .middle,
        2 => .right,
        else => null,
    };
}

fn is_string_state(state: vt.Parser.State) bool {
    return switch (state) {
        .osc_string, .dcs_entry, .dcs_param, .dcs_intermediate, .dcs_passthrough, .dcs_ignore, .sos_pm_apc_string => true,
        else => false,
    };
}

fn sequence_limit(state: vt.Parser.State) ?u32 {
    return switch (state) {
        .escape, .escape_intermediate, .csi_entry, .csi_intermediate, .csi_param => CSI_BYTES_MAX,
        .dcs_entry, .dcs_param, .dcs_intermediate, .dcs_passthrough, .sos_pm_apc_string => STRING_BYTES_MAX,
        // The OSC parser keeps at most its own fixed buffer and reads on to BEL or ST.
        .osc_string, .ground, .csi_ignore, .dcs_ignore => null,
    };
}

/// The VT state that reads a sequence to its end and dispatches nothing.
fn ignore_state(state: vt.Parser.State) vt.Parser.State {
    return switch (state) {
        .dcs_entry, .dcs_param, .dcs_intermediate, .dcs_passthrough => .dcs_ignore,
        .sos_pm_apc_string => .sos_pm_apc_string,
        else => .csi_ignore,
    };
}

test {
    _ = @import("input_test.zig");
}
