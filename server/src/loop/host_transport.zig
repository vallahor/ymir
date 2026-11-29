//! Platform choices for the host's local transport. Windows uses completion events; POSIX
//! uses readiness. The Windows listener keys its pipe instance to the slot it will hand off.

const std = @import("std");
const builtin = @import("builtin");
const Loop = @import("loop.zig");
const named_pipe = @import("named_pipe.zig");
const PipeStream = @import("pipe_stream.zig");
const win32 = @import("win32.zig");

pub const is_windows = switch (builtin.os.tag) {
    .windows => true,
    else => false,
};
pub const Stream = if (is_windows) PipeStream else void;
pub const Listener = if (is_windows) PipeListener else void;
pub const scheme = if (is_windows) "pipe" else "unix";

const PipeListener = struct {
    name: named_pipe.Name = .{},
    handle: ?win32.HANDLE = null,
    key: Loop.Token = 0,
    accept: PipeStream.Operation = .{},

    pub const Error = named_pipe.Error || Loop.Error || error{QueueFull};

    pub fn arm(
        listener: *PipeListener,
        loop: *Loop,
        first: bool,
        key: Loop.Token,
    ) Error!void {
        std.debug.assert(listener.handle == null);
        const handle = try named_pipe.listen(listener.name.slice(), first);
        errdefer named_pipe.close(handle);
        try loop.associate(handle, key);
        errdefer listener.accept.deinit(handle);
        try listener.accept.prepare();
        // accept_start does not change the event in the OVERLAPPED.
        switch (try named_pipe.accept_start(handle, &listener.accept.overlapped)) {
            .pending => listener.accept.pending = true,
            .connected => try loop.post(key),
        }
        listener.handle = handle;
        listener.key = key;
    }

    pub fn take(listener: *PipeListener, ev: Loop.Event) error{AcceptFailed}!win32.HANDLE {
        const handle = listener.handle orelse unreachable;
        std.debug.assert(ev.token == listener.key);
        if (ev.kind == .completion) {
            if (!listener.accept.finish(ev)) return error.AcceptFailed;
            if (ev.status != 0) return error.AcceptFailed;
        } else std.debug.assert(ev.kind == .posted);
        listener.accept.deinit(handle);
        listener.handle = null;
        return handle;
    }

    pub fn close(listener: *PipeListener) void {
        const handle = listener.handle orelse return;
        listener.accept.deinit(handle);
        named_pipe.close(handle);
        listener.handle = null;
    }
};

pub const StopError = error{SystemResources};
const CallingConvention = std.builtin.CallingConvention;
pub const console_call = if (is_windows) CallingConvention.winapi else CallingConvention.c;

pub fn install_stop(
    posix_handler: *const fn (std.posix.SIG) callconv(.c) void,
    console_handler: *const fn (u32) callconv(console_call) c_int,
) StopError!void {
    if (is_windows) {
        if (win32.SetConsoleCtrlHandler(console_handler, 1) == 0) return error.SystemResources;
        return;
    }
    var action: std.posix.Sigaction = .{
        .handler = .{ .handler = posix_handler },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.TERM, &action, null);
    std.posix.sigaction(.INT, &action, null);
    action.handler = .{ .handler = std.posix.SIG.IGN };
    std.posix.sigaction(.PIPE, &action, null);
}

pub fn remove_stop(console_handler: *const fn (u32) callconv(console_call) c_int) void {
    if (is_windows) _ = win32.SetConsoleCtrlHandler(console_handler, 0);
}
