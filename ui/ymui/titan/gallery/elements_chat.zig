//! The Chat view of the element API: a counter text, a button that adds a message, and one
//! row per message in a scroll view. The element test and the gallery page show it.

const std = @import("std");
const context = @import("ymui").context;
const elements = @import("ymui").elements;
const components = @import("../components.zig");

const Context = context.Context;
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
list_state: components.MeasuredList.State = .{},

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
        .child(components.MeasuredList.new(
        Chat,
        "list",
        &chat.list_state,
        chat.count,
        chat,
        Chat.row_key,
        Chat.measure_row,
        Chat.message_row,
        .{ .gap = .xs },
    ).flex_1().w_full().tag("list"));
}

fn row_key(_: *const Chat, index: u32) u64 {
    return index;
}

fn measure_row(_: *const Chat, ctx: *Context, _: u32, _: f32) f32 {
    return ctx.metrics.line;
}

fn message_row(chat: *Chat, index: u32, _: f32) Element {
    return div().px(.sm).bg(.surface).rounded(.round).hover(.{ .bg = .hover })
        .child(text(chat.messages[index]));
}

/// Adds the next message, or nothing when the list is full.
pub fn add(chat: *Chat, cx: *Cx) void {
    if (chat.count == MESSAGES_MAX) return;
    chat.messages[chat.count] = NAMES[chat.count % NAMES.len];
    chat.count += 1;
    cx.notify();
}
