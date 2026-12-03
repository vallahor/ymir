//! The Chat view of the element API: a counter text, a button that adds a message, and one
//! row per message in a scroll view. The element test and the gallery page show it.

const std = @import("std");
const elements = @import("elements.zig");

const Element = elements.Element;
const Window = elements.Window;
const Button = elements.Button;
const div = elements.div;
const text = elements.text;

/// The messages that the view keeps.
pub const MESSAGES_MAX = 32;

const NAMES = [_][]const u8{ "Hello", "How are you?", "Fine, thanks", "See you" };

const Chat = @This();

messages: [MESSAGES_MAX][]const u8 = undefined,
count: u32 = 0,

pub const Cx = elements.Cx(Chat);

/// A chat with its first `count` messages.
pub fn sample(count: u32) Chat {
    std.debug.assert(count <= MESSAGES_MAX);
    var chat: Chat = .{ .count = count };
    for (chat.messages[0..count], 0..) |*message, index| message.* = NAMES[index % NAMES.len];
    return chat;
}

pub fn render(chat: *Chat, window: *Window, cx: *Cx) Element {
    _ = window;
    return div().flex().flex_col().size_full().gap(.sm).p(.lg).tag("chat")
        .child(cx.fmt("Messages: {d}", .{chat.count}))
        .child(Button.new("add-message").tag("add").label("Add message")
            .on_click(cx.listener(Chat.add)))
        .child(div().flex_col().flex_1().w_full().gap(.xs).overflow_y_scroll().id("list")
        .tag("list")
        .children([]const u8, chat.messages[0..chat.count], message_row));
}

fn message_row(message: *const []const u8, index: u32) Element {
    _ = index;
    return div().px(.sm).bg(.surface).rounded(.round).hover(.{ .bg = .hover })
        .child(text(message.*));
}

/// Adds the next message, or nothing when the list is full.
pub fn add(chat: *Chat, cx: *Cx) void {
    if (chat.count == MESSAGES_MAX) return;
    chat.messages[chat.count] = NAMES[chat.count % NAMES.len];
    chat.count += 1;
    cx.notify();
}
