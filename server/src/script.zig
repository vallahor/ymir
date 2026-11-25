//! `ymir-server script FILE [ARG...]`: runs a Lua file on the native evaluator with the script
//! library (lua/script_lib.zig), outside any session. Text and returned values go to stdout;
//! console lines and the error go to stderr.
//!
//! Exit codes: 0 the script ran to its end; 1 the script failed (a syntax error, an uncaught
//! error, a limit); os.exit(code) gives code (0 to 255, another code gives 1); 2 a usage error
//! or a file that cannot be read.
const std = @import("std");
const Io = std.Io;
const engine = @import("lua/engine.zig");
const host = @import("lua/host.zig");
const script_lib = @import("lua/script_lib.zig");
const ast = @import("lua/ast.zig");

/// The largest script file.
pub const SOURCE_MAX = ast.SOURCE_MAX;

pub const EXIT_FAILED: u8 = 1;
pub const EXIT_USAGE: u8 = 2;

pub const USAGE =
    \\usage: ymir-server script FILE [ARG...]
    \\
;

/// Runs `args[0]` (the script file) with `args[1..]` as its arguments. `source`: the file's
/// bytes when the caller already read them with this bound; null reads the file here. `out`
/// and `err` are the process's stdout and stderr; the caller flushes them.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    source_read: ?[]const u8,
    out: *Io.Writer,
    err: *Io.Writer,
) !u8 {
    if (args.len == 0) {
        try err.writeAll(USAGE);
        return EXIT_USAGE;
    }
    const path = args[0];
    const gpa = init.gpa;
    const source = source_read orelse Io.Dir.cwd().readFileAlloc(
        init.io,
        path,
        init.arena.allocator(),
        .limited(SOURCE_MAX + 1),
    ) catch |e| {
        try err.print("error: cannot read {s}: {s}\n", .{ path, @errorName(e) });
        return EXIT_USAGE;
    };
    const chunk = try gpa.print("@{s}", .{path});
    defer gpa.free(chunk);
    var ctx: script_lib.Context = .{
        .gpa = gpa,
        .io = init.io,
        .env = init.environ_map,
        .args = args,
    };
    defer ctx.deinit();
    // Each line goes out when it is printed: a program that reads the script (proc.spawn) gets
    // it then, not at the end.
    var w: host.WriterHost = .{ .text = out, .console = err, .err = err, .flush_text = true };
    const end = try engine.run(
        gpa,
        w.host(),
        source,
        .{
            .chunk = chunk,
            .setup = script_lib.setup,
            .lib_ctx = &ctx,
            .prelude_sites = false,
        },
    );
    return switch (end) {
        .done => 0,
        .failed, .stopped => EXIT_FAILED,
        .exited => |code| if (code >= 0 and code <= 255) @intCast(code) else EXIT_FAILED,
    };
}
