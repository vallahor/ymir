//! The event loop module: the loop, its thread pool and the local socket transports.

pub const loop = @import("loop.zig");
pub const Loop = loop.Loop;
pub const Event = loop.Event;
pub const Token = loop.Token;
pub const timers = @import("timers.zig");
pub const pool = @import("pool.zig");
pub const Pool = pool.Pool;
pub const fd = @import("fd.zig");
pub const unix_socket = @import("unix_socket.zig");
pub const named_pipe = @import("named_pipe.zig");
pub const line_socket = @import("line_socket.zig");

test {
    _ = loop;
    _ = timers;
    _ = pool;
    _ = unix_socket;
    _ = named_pipe;
    _ = line_socket;
}
