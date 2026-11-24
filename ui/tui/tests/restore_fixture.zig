//! The restore tests run this program in a pseudo terminal. It opens the terminal, checks raw
//! mode, writes a frame, then ends the way its argument names (`stop`: it stops, and after
//! SIGCONT writes a second frame and exits). The test then checks that the
//! terminal is in its old state.

const std = @import("std");
const tui = @import("tui");
const c = std.c;

pub const panic = std.debug.FullPanic(tui.tty.panic);

const Mode = enum { exit, fail, panic, interrupt, terminate, hangup, stop };

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return 2;
    const path = args[1];
    const mode = std.meta.stringToEnum(Mode, args[2]) orelse return 2;
    // Messages of a panic or an error go to the terminal too, after the restore.
    const errors_fd = c.open(path, .{ .ACCMODE = .WRONLY, .NOCTTY = true });
    if (errors_fd < 0) return 2;
    if (c.dup2(errors_fd, 2) < 0) return 2;
    // A parent that starts the tests in a background job (`cmd &` without job control) leaves
    // SIGINT ignored, and the terminal keeps an ignored signal ignored. The signal cases test
    // the handlers, so the fixture starts with the default actions.
    const default: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for ([_]std.posix.SIG{ .INT, .TERM, .HUP }) |sig| std.posix.sigaction(sig, &default, null);

    var terminal: tui.tty.Tty = undefined;
    try terminal.open(.{ .path = path });
    defer terminal.close();
    const raw = try std.posix.tcgetattr(terminal.fd);
    if (raw.lflag.ICANON or raw.lflag.ECHO or raw.oflag.OPOST) return 3;
    try terminal.write("frame\n");
    try terminal.flush();
    switch (mode) {
        .exit => return 0,
        .fail => return error.FixtureFailed,
        .panic => @panic("fixture panic"),
        .interrupt => _ = c.raise(.INT),
        .terminate => _ = c.raise(.TERM),
        .hangup => _ = c.raise(.HUP),
        // Ctrl+Z: the test sees the stop, then sends SIGCONT.
        .stop => {
            tui.tty.stop_process();
            if (!tui.tty.active()) return 5;
            try terminal.write("back\n");
            try terminal.flush();
            return 0;
        },
    }
    // The signal did not end the process.
    return 4;
}
