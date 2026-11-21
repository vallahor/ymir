const std = @import("std");
const builtin = @import("builtin");
const ymir_server = @import("ymir_server");

const USAGE =
    \\usage: ymir-server [--version]
    \\       ymir-server script FILE [ARG...]
    \\       ymir-server fake-provider [--port N] [--text T] [--deltas N] [--tool CMD] [--delay MS] [--replay FILE]...
    \\       ymir-server provider-check FILE [--model M]
    \\       ymir-server plugin-check DIR [--config JSON] [--call OPERATION [--input JSON] [--repeat N]]
    \\       ymir-server plugin install|trust|enable|disable|config|inspect [ARG...] [--root DIR] [--state DIR]
    \\       ymir-server --run --root DIR --session ID [--backend fake] [--cwd DIR] [--state DIR]
    \\       ymir-server --host [--listen unix:DIR] [--project DIR]... [--state DIR]
    \\       ymir-server net-relay --socket PATH --listen HTTP_PORT,SOCKS_PORT -- COMMAND [ARG...]
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;
    defer out.flush() catch {};

    if (args.len >= 2 and std.mem.eql(u8, args[1], "script")) {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
        const err = &stderr_file.interface;
        defer err.flush() catch {};
        return ymir_server.script.run(init, args[2..], out, err);
    }
    const providers = ymir_server.providers.cli;
    if (args.len >= 2 and std.mem.eql(u8, args[1], "fake-provider")) {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
        defer stderr_file.interface.flush() catch {};
        return providers.fake_provider(init, args[2..], out, &stderr_file.interface);
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "provider-check")) {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
        defer stderr_file.interface.flush() catch {};
        return providers.provider_check(init, args[2..], out, &stderr_file.interface);
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "plugin-check")) {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
        defer stderr_file.interface.flush() catch {};
        return ymir_server.plugin.check.run(init, args[2..], out, &stderr_file.interface);
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "plugin")) {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
        defer stderr_file.interface.flush() catch {};
        return ymir_server.plugin.cli.run(init, args[2..], out, &stderr_file.interface);
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--run")) {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
        const err = &stderr_file.interface;
        defer err.flush() catch {};
        return ymir_server.runner.process.run(init, args[2..], out, err);
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "--host")) {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
        const err = &stderr_file.interface;
        defer err.flush() catch {};
        // The host runs on the event loop, which has no Windows code yet.
        if (comptime builtin.os.tag == .windows) {
            try err.writeAll("ymir-server: --host is not available on Windows yet\n");
            return 2;
        } else return ymir_server.host.serve.run(init, args[2..], out, err);
    }
    if (args.len >= 2 and std.mem.eql(u8, args[1], "net-relay")) {
        var stderr_buffer: [1024]u8 = undefined;
        var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
        const err = &stderr_file.interface;
        defer err.flush() catch {};
        return ymir_server.sandbox.relay.run(io, args[2..], err);
    }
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
