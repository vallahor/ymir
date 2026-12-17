//! Why the GUI process ends, written to stderr. The restart tool keeps the GUI's stderr in
//! `gui.log` of the state folder, so an exit with no crash report still says why: an error
//! from main writes its name and its error return trace, and a frame loop writes the reason it
//! ended once.

const std = @import("std");
const input = @import("input.zig");

/// Why the frame loop of a window ended. A run writes one, when its loop ends.
pub const QuitReason = enum(u8) {
    /// The window's close button (SDL_EVENT_WINDOW_CLOSE_REQUESTED); the quit guard let it go.
    window_close,
    /// The app quit (Cmd+Q, SDL_EVENT_QUIT); the quit guard let it go.
    app_quit,
    /// The user answered the quit dialog: Keep running, Stop and save, or a second quit.
    quit_dialog,
    /// Stop and save paused the subagents, or its deadline passed.
    pause_settled,
    /// The host told its clients to close (`host_closing` with `close_clients`).
    host_closing,
    /// `--frames N` drew its frames.
    frames_max,
};

/// The reason of a quit that a window asked.
pub fn of_request(request: input.Quit) QuitReason {
    return switch (request) {
        .window_close => .window_close,
        .app_quit => .app_quit,
    };
}

/// Writes the reason a frame loop ended.
pub fn write_quit(err_out: *std.Io.Writer, reason: QuitReason) std.Io.Writer.Error!void {
    try err_out.print("ymir: quit: {t}\n", .{reason});
    try err_out.flush();
}

/// The exit code of main's `result`. An error writes its name and its error return trace to
/// `err_out` and gives 1.
pub fn exit_code(
    err_out: *std.Io.Writer,
    result: anyerror!u8,
    trace: ?*std.builtin.StackTrace,
) u8 {
    return result catch |err| {
        // A failed write leaves only the exit code; there is no other place to say why.
        write_error(err_out, err, trace) catch return 1;
        return 1;
    };
}

fn write_error(
    err_out: *std.Io.Writer,
    err: anyerror,
    trace: ?*std.builtin.StackTrace,
) std.Io.Writer.Error!void {
    try err_out.print("ymir: main returned error.{t}\n", .{err});
    if (trace) |item| {
        var term: std.Io.Terminal = .{ .writer = err_out, .mode = .no_color, .style = .{} };
        try std.debug.writeErrorReturnTrace(item, &term);
    } else {
        try err_out.writeAll("ymir: this build keeps no error return trace\n");
    }
    try err_out.flush();
}
