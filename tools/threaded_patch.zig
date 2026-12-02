//! Writes std's `Io/Threaded.zig` with a fix for thread parking on Windows, as a file of its own
//! that shared/io_threaded.zig imports on Windows (build.zig `io_threaded_module`):
//!
//!   threaded-patch ZIG_EXE OUT
//!
//! The input is `Io/Threaded.zig` in the `std_dir` that `ZIG_EXE env` prints: the std of the
//! zig that runs the build (Zig 0.17.1, MIT licence, Copyright (c) Zig contributors;
//! THIRD_PARTY.md). It is patched at build time, not copied into the repository, so it always
//! matches the std of the build.
//!
//! The defect (Zig 0.17.1 lib/std/Io/Threaded.zig): on Windows `park` (line 18846) returns
//! when NtWaitForAlertByThreadId returns STATUS_ALERTED (lines 18869-18876), and its callers
//! (`ParkingMutex.lock` 18674-18706, `parking_futex.wait` 18375-18483, `parking_sleep.sleep`)
//! take each return as their own unpark. A thread alert that no wait took makes the next park
//! return at once. `ParkingMutex.lock` then returns with its stack `Waiter` still in the list;
//! a later `unlock` writes `p.next = null` into that dead frame (the ReleaseFast ymir.exe crash),
//! and a timed futex wait returns at once with its waiter still in the bucket. std already has
//! the cure for NetBSD and Illumos, where a park can also return early: every unpark sets the
//! waiter's flag first (`need_unpark_flag`), and park waits again until its flag is set. The
//! edits turn that on for Windows and keep the first deadline when park waits again.
//!
//! Each edit must match exactly once: a std with other text stops the build here.
// no reference test: the defect is in std, which has no test of a pending alert (grep
// "NtAlertThreadByThreadId" in lib/std/Io/Threaded/test.zig: none). The proof is the Windows
// test in shared/io_threaded.zig, red on std and green on this file, and the GUI run on Windows.
const std = @import("std");

/// The largest std file that is read: Threaded.zig is about 800 KB.
const SOURCE_BYTES_MAX = 8 << 20;
/// The largest output of `zig env`: about 2 KB.
const ENV_BYTES_MAX = 1 << 20;

const Edit = struct { old: []const u8, new: []const u8 };

const EDITS = [_]Edit{
    // A module of its own: std through its module name, and without std's own test files.
    .{
        .old = "const std = @import(\"../std.zig\");\n",
        .new = "const std = @import(\"std\");\n",
    },
    .{
        .old = "test {\n    _ = @import(\"Threaded/test.zig\");\n}\n",
        .new = "",
    },
    .{
        .old = "const need_unpark_flag = switch (native_os) {\n    .netbsd, .illumos => true,\n",
        .new = "const need_unpark_flag = switch (native_os) {\n" ++
            "    // ymir: a Windows park can return on an alert that is not its unpark.\n" ++
            "    .windows, .netbsd, .illumos => true,\n",
    },
    .{
        .old = "            const raw_timeout = timeoutToWindowsInterval(timeout);\n",
        .new = "            const deadline = windowsDeadline(timeout);\n",
    },
    .{
        .old =
        \\            switch (windows.ntdll.NtWaitForAlertByThreadId(
        \\                addr_hint,
        \\                if (raw_timeout) |*t| t else null,
        \\            )) {
        \\                .ALERTED => return,
        \\                .TIMEOUT => return error.Timeout,
        \\                else => unreachable,
        \\            }
        \\
        ,
        .new =
        \\            // ymir: an alert that no wait took also returns ALERTED, so only the unpark
        \\            // flag, which every unpark sets first, says that the unpark is ours.
        \\            while (!unpark_flag.swap(false, .acquire)) {
        \\                const raw_timeout = timeoutToWindowsInterval(deadline);
        \\                switch (windows.ntdll.NtWaitForAlertByThreadId(
        \\                    addr_hint,
        \\                    if (raw_timeout) |*t| t else null,
        \\                )) {
        \\                    .ALERTED => {},
        \\                    .TIMEOUT => return error.Timeout,
        \\                    else => unreachable,
        \\                }
        \\            }
        \\
        ,
    },
    .{
        .old = "/// The API on NetBSD and Illumos sucks",
        .new =
        \\/// ymir: `timeout` as a deadline: a park that waits again keeps its first deadline.
        \\fn windowsDeadline(timeout: Io.Timeout) Io.Timeout {
        \\    return switch (timeout) {
        \\        .none, .deadline => timeout,
        \\        .duration => |d| .{ .deadline = .{
        \\            .raw = nowWindows(d.clock).addDuration(d.raw),
        \\            .clock = d.clock,
        \\        } },
        \\    };
        \\}
        \\
        \\/// The API on NetBSD and Illumos sucks
        ,
    },
};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.log.err("usage: threaded-patch ZIG_EXE OUT", .{});
        return 2;
    }
    const env = try std.process.run(arena, io, .{
        .argv = &.{ args[1], "env" },
        .stdout_limit = .limited(ENV_BYTES_MAX),
    });
    if (env.term != .exited or env.term.exited != 0) {
        std.log.err("{s} env: {any}: {s}", .{ args[1], env.term, env.stderr });
        return 1;
    }
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const paths = std.zon.parse.fromSlice(struct { std_dir: []const u8 }, .{
        .gpa = arena,
        .arena = arena,
        .source = try arena.dupeSentinel(u8, env.stdout, 0),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            diagnostics.log("zig env");
            return 1;
        },
    };
    const source_path = try std.fs.path.join(arena, &.{ paths.std_dir, "Io", "Threaded.zig" });
    const cwd = std.Io.Dir.cwd();
    var text = try cwd.readFileAlloc(io, source_path, arena, .limited(SOURCE_BYTES_MAX));
    for (EDITS, 0..) |edit, index| {
        const matches = std.mem.count(u8, text, edit.old);
        if (matches != 1) {
            std.log.err("{s}: edit {d} matches {d} times, not once; this tool fits the std " ++
                "of Zig 0.17.1 (tools/threaded_patch.zig)", .{ source_path, index, matches });
            return 1;
        }
        text = try std.mem.replaceOwned(u8, arena, text, edit.old, edit.new);
    }
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = text });
    return 0;
}
