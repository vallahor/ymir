//! Measure a bounded tree of regular files without opening files or following links.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Page = @FieldType(@import("ymir_app").App, "storage_page");
const Size = Page.Size;
const DEPTH_MAX = 24;
const STEPS_MAX = 24_000;

pub fn measure(io: Io, dir: Dir, name: []const u8) Size {
    const root = dir.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch |err|
        return switch (err) {
            error.FileNotFound => .missing,
            else => .unreadable,
        };
    var stack: [DEPTH_MAX]Dir.Iterator = undefined;
    stack[0] = root.iterateAssumeFirstIteration();
    var depth: u8 = 1;
    defer for (stack[0..depth]) |*iter| iter.reader.dir.close(io);
    var bytes: u64 = 0;
    for (0..STEPS_MAX) |_| {
        const iter = &stack[depth - 1];
        const entry = (iter.next(io) catch return .unreadable) orelse {
            iter.reader.dir.close(io);
            depth -= 1;
            if (depth == 0) return .{ .bytes = bytes };
            continue;
        };
        const parent = iter.reader.dir;
        if (entry.kind == .directory) {
            if (depth == DEPTH_MAX) return .limit;
            const child = parent.openDir(io, entry.name, .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch return .unreadable;
            stack[depth] = child.iterateAssumeFirstIteration();
            depth += 1;
        } else if (entry.kind == .file or entry.kind == .unknown) {
            const stat = parent.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err|
                switch (err) {
                    error.FileNotFound => continue,
                    else => return .unreadable,
                };
            if (stat.kind == .file) bytes +|= stat.size;
        }
    }
    return .limit;
}
