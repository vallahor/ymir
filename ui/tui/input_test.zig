//! Golden tests of the input parser: byte sequences to events. Each case also runs cut in two
//! reads at every position (a long case at its boundary positions) and must give the same events.

const std = @import("std");
const testing = std.testing;
const event = @import("event.zig");
const input = @import("input.zig");

/// Feed the parts as separate reads at time 0, then end the waits; one line per event.
fn run(gpa: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    // The VT parser warns about the sequences that these cases drop on purpose.
    testing.log_level = .err;
    var parser: input.Parser = .init();
    defer parser.deinit(gpa);
    var events: event.EventList = .empty;
    defer events.deinit(gpa);
    for (parts) |part| try parser.feed(gpa, part, 0, &events);
    try parser.flush(gpa, 10_000, &events);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (0..events.events.items.len) |index| {
        if (index > 0) try out.writer.writeByte('\n');
        try events.describe(@intCast(index), &out.writer);
    }
    return out.toOwnedSlice();
}

fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    @setEvalBranchQuota(count * 4 + 100);
    var out: [text.len * count]u8 = undefined;
    for (0..count) |index| @memcpy(out[index * text.len ..][0..text.len], text);
    const result = out;
    return &result;
}

/// An input up to this size is cut at every byte.
const CUT_ALL_BYTES_MAX = 256;

fn near_boundary(cut: usize, target: usize, radius: usize) bool {
    return cut + radius >= target and cut <= target + radius;
}

/// The cuts of a long input at 0, 1, CSI/OSC prefix, CSI/string limits (+/-1), representative
/// interior points, end, and each control byte.
fn cut_tested(bytes: []const u8, cut: usize) bool {
    if (bytes.len <= CUT_ALL_BYTES_MAX) return true;
    // 0, 1, and CSI/OSC prefix bytes, plus end.
    if (cut <= 8 or cut + 2 >= bytes.len) return true;
    if (near_boundary(cut, input.CSI_BYTES_MAX, 1)) return true;
    if (near_boundary(cut, input.STRING_BYTES_MAX, 1)) return true;
    const quarter = bytes.len / 4;
    if (cut == quarter or cut == bytes.len / 2 or cut == quarter * 3) return true;
    for ([_]u8{ bytes[cut - 1], bytes[cut] }) |byte| switch (byte) {
        0x1b, 0x07, '[', ']', ';', '\\' => return true,
        else => {},
    };
    return false;
}

fn expect_events(bytes: []const u8, expected: []const u8) !void {
    const gpa = testing.allocator;
    const whole = try run(gpa, &.{bytes});
    defer gpa.free(whole);
    try testing.expectEqualStrings(expected, whole);
    for (0..bytes.len + 1) |cut| {
        if (!cut_tested(bytes, cut)) continue;
        const got = try run(gpa, &.{ bytes[0..cut], bytes[cut..] });
        defer gpa.free(got);
        testing.expectEqualStrings(expected, got) catch |err| {
            std.debug.print("cut at byte {d}\n", .{cut});
            return err;
        };
    }
}

test "plain bytes are keys and UTF-8 is one key per code point" {
    try expect_events("a", "key 'a' text=\"a\"");
    try expect_events("A", "key shift+'a' text=\"A\"");
    try expect_events(" ", "key ' ' text=\" \"");
    try expect_events("é", "key 'é' text=\"é\"");
    try expect_events("日本", "key '日' text=\"日\"\nkey '本' text=\"本\"");
    try expect_events("🙂", "key '🙂' text=\"🙂\"");
}

test "controls are Enter, Tab, Backspace and Ctrl keys" {
    try expect_events("\r", "key enter");
    try expect_events("\t", "key tab");
    try expect_events("\x7f", "key backspace");
    try expect_events("\x08", "key ctrl+backspace");
    try expect_events("\x01", "key ctrl+'a'");
    try expect_events("\x1a", "key ctrl+'z'");
    try expect_events("\n", "key ctrl+'j'");
    try expect_events("\x00", "key ctrl+' '");
    try expect_events("\x1c\x1d\x1e\x1f", "key ctrl+'\\'\nkey ctrl+']'\nkey ctrl+'^'\nkey ctrl+'_'");
}

test "ESC alone is Esc after the wait; ESC and a key is Alt" {
    try expect_events("\x1b", "key escape");
    try expect_events("\x1b\x1b", "key escape\nkey escape");
    try expect_events("\x1ba", "key alt+'a'");
    try expect_events("\x1bA", "key alt+shift+'a'");
    try expect_events("\x1b ", "key alt+' '");
    try expect_events("\x1b\r", "key alt+enter");
    try expect_events("\x1b\x7f", "key alt+backspace");
    try expect_events("\x1b\x01", "key ctrl+alt+'a'");
    try expect_events("\x1bé", "key alt+'é'");
    // ESC and a byte that can start a sequence: Alt and that key when nothing follows.
    try expect_events("\x1b[", "key alt+'['");
    try expect_events("\x1bO", "key alt+shift+'o'");
    try expect_events("\x1b]", "key alt+']'");
    try expect_events("\x1bP", "key alt+shift+'p'");
    // ESC O and a byte that is no SS3 key: Alt+O, then the byte.
    try expect_events("\x1bOx", "key alt+shift+'o'\nkey 'x' text=\"x\"");
}

test "shell exclusion: F6 is a terminal key with no text" {
    try expect_events("\x1b[17~", "key f6");
}

test "CSI and SS3 keys with modifiers" {
    try expect_events("\x1b[A\x1b[B\x1b[C\x1b[D", "key up\nkey down\nkey right\nkey left");
    try expect_events("\x1b[1;5A", "key ctrl+up");
    try expect_events("\x1b[1;2D", "key shift+left");
    try expect_events("\x1b[1;15C", "key ctrl+alt+super+right");
    try expect_events("\x1b[H\x1b[F", "key home\nkey end");
    try expect_events("\x1bOA\x1bOH", "key up\nkey home");
    try expect_events("\x1bOP\x1bOQ\x1bOR\x1bOS", "key f1\nkey f2\nkey f3\nkey f4");
    try expect_events("\x1b[1;5P", "key ctrl+f1");
    try expect_events("\x1b[2~\x1b[3~", "key insert\nkey delete");
    try expect_events("\x1b[5;3~\x1b[6~", "key alt+page_up\nkey page_down");
    try expect_events("\x1b[1~\x1b[4~", "key home\nkey end");
    try expect_events("\x1b[15~\x1b[24;5~", "key f5\nkey ctrl+f12");
    try expect_events("\x1b[Z", "key shift+tab");
    // Without a cursor position request, CSI 1 ; 2 R is Shift+F3.
    try expect_events("\x1b[1;2R", "key shift+f3");
    try expect_events("\x1b[13~", "key f3");
}

test "kitty keyboard keys" {
    try expect_events("\x1b[27u", "key escape");
    try expect_events("\x1b[97;5u", "key ctrl+'a'");
    try expect_events("\x1b[13;2u", "key shift+enter");
    try expect_events("\x1b[127;3u", "key alt+backspace");
    try expect_events("\x1b[57414u", "key enter");
    try expect_events("\x1b[105;6u", "key ctrl+shift+'i'");
    // A private use key that the list does not name gives nothing.
    try expect_events("\x1b[57399u", "");
    // Sub-parameters (event types, alternate keys) need flags that the TUI does not push; the
    // VT parser drops such a CSI.
    try expect_events("\x1b[97;5:2ub", "key 'b' text=\"b\"");
}

test "Shift+Backspace and Shift+Delete under Kitty CSI-u and modifyOtherKeys" {
    // Kitty CSI-u and CSI-tilde forms.
    try expect_events("\x1b[127;2u", "key shift+backspace");
    try expect_events("\x1b[3;2~", "key shift+delete");
    try expect_events("\x1b[3;2u", "key shift+delete");
    try expect_events("\x1b[57425;2u", "key shift+delete");
    // xterm modifyOtherKeys format 2 (`CSI 27 ; mods ; keycode ~`).
    try expect_events("\x1b[27;2;127~", "key shift+backspace");
    try expect_events("\x1b[27;2;8~", "key shift+backspace");
    try expect_events("\x1b[27;2;3~", "key shift+delete");
    try expect_events("\x1b[27;2;13~", "key shift+enter");
    try expect_events("\x1b[27;3;13~", "key alt+enter");
}

test "focus events" {
    try expect_events("\x1b[I\x1b[O", "focus_gained\nfocus_lost");
}

test "SGR mouse: buttons, modifiers, motion, wheel and clicks" {
    try expect_events("\x1b[<0;10;5M\x1b[<0;10;5m", "mouse left press 9,4\nmouse left release 9,4");
    try expect_events("\x1b[<2;1;1M", "mouse right press 0,0");
    try expect_events("\x1b[<1;1;1M", "mouse middle press 0,0");
    try expect_events("\x1b[<128;1;1M\x1b[<129;1;1M", "mouse back press 0,0\nmouse forward press 0,0");
    try expect_events("\x1b[<20;2;2M", "mouse ctrl+shift+left press 1,1");
    try expect_events("\x1b[<8;2;2M", "mouse alt+left press 1,1");
    try expect_events("\x1b[<32;4;4M", "motion 3,3 left");
    try expect_events("\x1b[<35;4;4M", "motion 3,3");
    try expect_events("\x1b[<64;3;3M\x1b[<65;3;3M", "wheel 2,2 by 0,-1\nwheel 2,2 by 0,1");
    try expect_events("\x1b[<66;3;3M\x1b[<67;3;3M", "wheel 2,2 by -1,0\nwheel 2,2 by 1,0");
    // Presses at the same cell within the click interval count 2 and 3, then start at 1.
    try expect_events(
        "\x1b[<0;1;1M\x1b[<0;1;1m\x1b[<0;1;1M\x1b[<0;1;1m\x1b[<0;1;1M\x1b[<0;1;1M",
        "mouse left press 0,0\nmouse left release 0,0\nmouse left press 0,0 x2\n" ++
            "mouse left release 0,0 x2\nmouse left press 0,0 x3\nmouse left press 0,0",
    );
    // Another cell starts at 1.
    try expect_events("\x1b[<0;1;1M\x1b[<0;2;1M", "mouse left press 0,0\nmouse left press 1,0");
}

test "the click count ends after the click interval" {
    const gpa = testing.allocator;
    var parser: input.Parser = .init();
    defer parser.deinit(gpa);
    var events: event.EventList = .empty;
    defer events.deinit(gpa);
    try parser.feed(gpa, "\x1b[<0;1;1M", 1000, &events);
    try parser.feed(gpa, "\x1b[<0;1;1M", 1000 + input.CLICK_INTERVAL_MS, &events);
    try parser.feed(gpa, "\x1b[<0;1;1M", 1001 + 2 * input.CLICK_INTERVAL_MS, &events);
    try testing.expectEqual(1, events.events.items[0].data.mouse.clicks);
    try testing.expectEqual(2, events.events.items[1].data.mouse.clicks);
    try testing.expectEqual(1, events.events.items[2].data.mouse.clicks);
}

test "bracketed paste is one event with every byte of the body" {
    try expect_events("\x1b[200~hello\x1b[201~", "paste \"hello\"");
    try expect_events("\x1b[200~\x1b[201~", "paste \"\"");
    try expect_events("\x1b[200~a\x1b[Ab\r\n\x1b[201~", "paste \"a\\u001b[Ab\\r\\n\"");
    // Bytes that start like the end marker are text.
    try expect_events("\x1b[200~x\x1b[201y\x1b[20\x1b[201~", "paste \"x\\u001b[201y\\u001b[20\"");
    try expect_events("\x1b[200~\x1b\x1b[201~", "paste \"\\u001b\"");
    try expect_events("a\x1b[200~p\x1b[201~b", "key 'a' text=\"a\"\npaste \"p\"\nkey 'b' text=\"b\"");
}

test "a paste longer than the limit keeps its start and says so" {
    const gpa = testing.allocator;
    var parser: input.Parser = .init();
    defer parser.deinit(gpa);
    var events: event.EventList = .empty;
    defer events.deinit(gpa);
    const body = try gpa.alloc(u8, input.PASTE_BYTES_MAX + 10);
    defer gpa.free(body);
    @memset(body, 'x');
    try parser.feed(gpa, "\x1b[200~", 0, &events);
    try parser.feed(gpa, body, 0, &events);
    try parser.feed(gpa, "\x1b[201~z", 0, &events);
    try testing.expectEqual(2, events.events.items.len);
    const paste = events.events.items[0].data.paste;
    try testing.expect(paste.truncated);
    try testing.expectEqual(input.PASTE_BYTES_MAX, paste.text.len);
    try testing.expectEqual('z', events.events.items[1].data.key.codepoint);
}

test "events keep the byte order" {
    try expect_events("a\x1b[Ab\x1b[<0;1;1Mc", "key 'a' text=\"a\"\nkey up\nkey 'b' text=\"b\"\nmouse left press 0,0\nkey 'c' text=\"c\"");
}

test "a sequence over the limits is dropped and the input goes on" {
    try expect_events("\x1b[" ++ comptime repeat("1;", 40) ++ "Ab", "key 'b' text=\"b\"");
    // More than 8 parameters.
    try expect_events("\x1b[1;2;3;4;5;6;7;8;9Ab", "key 'b' text=\"b\"");
    // A long OSC is read to its end.
    try expect_events("\x1b]52;" ++ comptime repeat("x", 5000) ++ "\x07b", "key 'b' text=\"b\"");
    // OSC, DCS and APC replies give no key; their ST is no Alt+\.
    try expect_events("\x1b]11;rgb:0000/0000/0000\x1b\\b", "key 'b' text=\"b\"");
    try expect_events("\x1bP>|ghostty 1.2\x1b\\b", "key 'b' text=\"b\"");
    try expect_events("\x1b_Gi=1;OK\x1b\\b", "key 'b' text=\"b\"");
}

test "broken UTF-8 is U+FFFD" {
    try expect_events("\xff", "key '\u{fffd}' text=\"\u{fffd}\"");
    try expect_events("\xc3a", "key '\u{fffd}' text=\"\u{fffd}\"\nkey 'a' text=\"a\"");
    // A code point cut at the end of the input waits, then is broken.
    try expect_events("\xe6\x97", "key '\u{fffd}' text=\"\u{fffd}\"");
}

test "the ESC wait: the deadline, then Esc; a longer sequence is dropped later" {
    const gpa = testing.allocator;
    var parser: input.Parser = .init();
    defer parser.deinit(gpa);
    var events: event.EventList = .empty;
    defer events.deinit(gpa);

    try testing.expectEqual(null, parser.deadline_ms());
    try parser.feed(gpa, "\x1b", 100, &events);
    try testing.expectEqual(100 + input.ESC_WAIT_MS, parser.deadline_ms().?);
    try parser.flush(gpa, 100 + input.ESC_WAIT_MS - 1, &events);
    try testing.expectEqual(0, events.events.items.len);
    try parser.flush(gpa, 100 + input.ESC_WAIT_MS, &events);
    try testing.expectEqual(.escape, events.events.items[0].data.key.code);
    try testing.expectEqual(null, parser.deadline_ms());

    events.clear();
    try parser.feed(gpa, "\x1b[1;", 200, &events);
    try testing.expectEqual(200 + input.SEQUENCE_WAIT_MS, parser.deadline_ms().?);
    try parser.flush(gpa, 200 + input.SEQUENCE_WAIT_MS, &events);
    try testing.expectEqual(0, events.events.items.len);
    try parser.feed(gpa, "A", 800, &events);
    try testing.expectEqual('a', events.events.items[0].data.key.codepoint);

    // A paste waits for its end with no deadline.
    events.clear();
    try parser.feed(gpa, "\x1b[200~abc", 900, &events);
    try testing.expectEqual(null, parser.deadline_ms());
}

test "replies to the capability queries" {
    const gpa = testing.allocator;
    var parser: input.Parser = .init();
    defer parser.deinit(gpa);
    var events: event.EventList = .empty;
    defer events.deinit(gpa);

    parser.expect_cursor_position();
    try parser.feed(gpa, "\x1b[?1u\x1b[?2026;2$y\x1b[3;7R\x1b[?62;22c", 0, &events);
    try testing.expectEqual(0, events.events.items.len);
    try testing.expect(parser.kitty_keyboard);
    const replies = parser.take_replies();
    try testing.expectEqual(4, replies.len);
    try testing.expectEqual(1, replies[0].kitty_keyboard);
    try testing.expectEqual(2026, replies[1].mode_report.mode);
    try testing.expectEqual(2, replies[1].mode_report.state);
    try testing.expectEqual(2, replies[2].cursor_position.row);
    try testing.expectEqual(6, replies[2].cursor_position.column);
    try testing.expectEqual(.primary_attributes, std.meta.activeTag(replies[3]));
    try testing.expectEqual(0, parser.take_replies().len);

    // The request is used: the next CSI 1 ; 2 R is a key again.
    try parser.feed(gpa, "\x1b[1;2R", 0, &events);
    try testing.expectEqual(.f3, events.events.items[0].data.key.code);
}
