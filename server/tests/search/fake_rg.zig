//! A fake `rg` for the search tests: it prints one file name and a NUL, then hangs until it
//! is killed (at most a minute).
const std = @import("std");

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    try stdout.interface.writeAll("a.txt\x00");
    try stdout.interface.flush();
    try io.sleep(.fromSeconds(60), .awake);
    return 0;
}
