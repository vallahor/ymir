//! The installed one-shot client when the GUI is not enabled.
const std = @import("std");
const oneshot = @import("oneshot");

const Help = enum { @"--help", @"-h" };
const MainError = std.process.Args.ToSliceError || oneshot.MainError;

pub fn main(init: std.process.Init) MainError!u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const flags = if (args.len == 0) args else args[1..];
    if (oneshot.wanted(flags)) return oneshot.main_run(init, flags);

    const help = flags.len == 1 and std.meta.stringToEnum(Help, flags[0]) != null;
    const file = if (help) std.Io.File.stdout() else std.Io.File.stderr();
    var writer = file.writer(init.io, &.{});
    try writer.interface.writeAll(oneshot.USAGE);
    try writer.interface.flush();
    return @backingInt(if (help) oneshot.Exit.done else oneshot.Exit.usage);
}
