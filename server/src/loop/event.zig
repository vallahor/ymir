//! Types that the loop and its kernel backends share.

const std = @import("std");

/// A value that the loop owner chooses for each source; the loop hands it back in events.
/// The top two bits are reserved for the backends.
pub const Token = u64;
pub const TOKEN_MAX: Token = (1 << 62) - 1;

pub const Interest = bitpack struct(u8) {
    read: bool = false,
    write: bool = false,
    _: u6 = 0,
};

pub const Event = struct {
    token: Token,
    kind: Kind,
    /// Windows completions: bytes moved by the finished operation.
    bytes: u32 = 0,
    /// Windows completions: the OVERLAPPED of the finished operation.
    overlapped: ?*anyopaque = null,
    /// Windows completions: the NTSTATUS of the finished operation (0 is success).
    status: u32 = 0,

    pub const Kind = enum(u8) {
        /// The fd can be read, or the peer closed it (a read returns 0).
        readable,
        writable,
        timer,
        posted,
        signal,
        process_exit,
        /// Windows: an overlapped operation on an associated handle finished.
        completion,
    };
};

comptime {
    std.debug.assert(@sizeOf(Interest) == 1);
}
