const std = @import("std");
const ymir_server = @import("ymir_server");

const USAGE =
    \\usage: ymir-server [--version]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;
    defer out.flush() catch {};

    if (args.len == 2 and std.mem.eql(u8, args[1], "--version")) {
        try out.print("ymir-server {s} (sqlite {s})\n", .{
            ymir_server.build_id,
            ymir_server.sqlite.library_version(),
        });
        return 0;
    }
    try out.writeAll(USAGE);
    return 2;
}
