//! ymir-tui. For now only the event inspector: `ymir-tui --inspect-events` prints each input
//! event on its own line, to check what the terminal sends and how the parser reads it.

const std = @import("std");
const tui = @import("tui");
const ymui = @import("ymui");

pub const panic = std.debug.FullPanic(tui.tty.panic);

const USAGE = "usage: ymir-tui --inspect-events\n";
const READ_BYTES_MAX = 4096;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--inspect-events")) {
        try inspect_events(init.gpa, init.io);
        return 0;
    }
    var stderr_buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    try stderr.interface.writeAll(USAGE);
    try stderr.interface.flush();
    return 2;
}

/// Print the events until Ctrl+C or q.
fn inspect_events(gpa: std.mem.Allocator, io: std.Io) !void {
    var terminal: tui.tty.Tty = undefined;
    try terminal.open(.{});
    defer terminal.close();
    var parser = tui.input.Parser.init();
    defer parser.deinit(gpa);
    var events: ymui.EventList = .empty;
    defer events.deinit(gpa);

    try terminal.write("event inspector: Ctrl+C or q quits\r\n");
    try append_size(gpa, &terminal, &events);
    var read_buffer: [READ_BYTES_MAX]u8 = undefined;
    var line_buffer: [512]u8 = undefined;
    // One pass per wake, until the user quits.
    while (true) {
        const now_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        var timeout_ms: ?u32 = null;
        if (parser.deadline_ms()) |deadline| timeout_ms = @intCast(std.math.clamp(deadline - now_ms, 0, 1000));
        const ready = try terminal.wait(timeout_ms);
        const woke_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        if (ready.resize) try append_size(gpa, &terminal, &events);
        if (ready.input) {
            const count = try terminal.read(&read_buffer);
            try parser.feed(gpa, read_buffer[0..count], woke_ms, &events);
        }
        try parser.flush(gpa, woke_ms, &events);
        for (parser.take_replies()) |reply| {
            var w: std.Io.Writer = .fixed(&line_buffer);
            try write_reply(&w, reply);
            try w.writeAll("\r\n");
            try terminal.write(w.buffered());
        }
        var quit = false;
        for (events.events.items, 0..) |item, index| {
            var w: std.Io.Writer = .fixed(&line_buffer);
            events.describe(@intCast(index), &w) catch {};
            try terminal.write(w.buffered());
            try terminal.write("\r\n");
            if (is_quit(item.data)) quit = true;
        }
        events.clear();
        try terminal.flush();
        if (quit) return;
    }
}

fn append_size(gpa: std.mem.Allocator, terminal: *tui.tty.Tty, events: *ymui.EventList) !void {
    const size = try terminal.size();
    try events.append(gpa, .{ .resize = .{ .width = @floatFromInt(size.columns), .height = @floatFromInt(size.rows) } });
}

fn is_quit(data: ymui.event.Data) bool {
    const key = switch (data) {
        .key => |key| key,
        else => return false,
    };
    if (key.code != .codepoint) return false;
    if (key.codepoint == 'c' and key.mods.ctrl) return true;
    return key.codepoint == 'q' and @as(u8, @bitCast(key.mods)) == 0;
}

fn write_reply(w: *std.Io.Writer, reply: tui.input.Reply) std.Io.Writer.Error!void {
    switch (reply) {
        .primary_attributes => try w.writeAll("reply primary_attributes"),
        .mode_report => |report| try w.print("reply mode {d} state {d}", .{ report.mode, report.state }),
        .kitty_keyboard => |flags| try w.print("reply kitty_keyboard flags {d}", .{flags}),
        .cursor_position => |position| try w.print("reply cursor_position {d},{d}", .{ position.row, position.column }),
    }
}
