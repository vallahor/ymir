//! The event loop module: the loop, its thread pool and the local socket transports.

pub const Loop = @import("loop.zig");
pub const Event = Loop.Event;
pub const Token = Loop.Token;
pub const timers = @import("timers.zig");
pub const pool = @import("pool.zig");
pub const Pool = pool.Pool;
pub const fd = @import("fd.zig");
pub const unix_socket = @import("unix_socket.zig");
pub const named_pipe = @import("named_pipe.zig");
pub const line_socket = @import("line_socket.zig");

test {
    _ = Loop;
    _ = timers;
    _ = pool;
    _ = unix_socket;
    _ = named_pipe;
    _ = line_socket;
}
