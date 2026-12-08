const std = @import("std");
const ymir_server = @import("ymir_server");

const USAGE =
    \\usage: ymir-server --version
    \\       ymir-server -p PROMPT [OPTIONS] [DIR]
    \\       ymir-server script FILE [ARG...]
    \\       ymir-server fake-provider [--port N] [--text T] [--deltas N] [--tool CMD] [--delay MS] [--replay FILE]...
    \\       ymir-server provider-check FILE [--model M]
    \\
++ "       ymir-server plugin-check DIR [--config JSON] [--call OPERATION [--input JSON] " ++
    "[--repeat N]] [--root DIR] [--state DIR]\n" ++
    \\       ymir-server plugin install|trust|enable|disable|config|inspect [ARG...] [--root DIR] [--state DIR]
    \\       ymir-server pool [--state DIR] <action> [ARG...]
    \\       ymir-server vault set|list|delete|grant|revoke|status [ARG...] (vault help)
    \\       ymir-server mcp ... (mcp --help)
    \\       ymir-server --mcp-stdio SOCKET
    \\       ymir-server antigravity usage
    \\       ymir-server --run --root DIR --session ID [--backend ymir|fake] [--cwd DIR] [--state DIR]
    \\       ymir-server --host [--listen unix:DIR] [--project DIR]... [--state DIR]
    \\       ymir-server update --check
    \\       ymir-server net-relay --socket PATH --listen HTTP_PORT,SOCKS_PORT -- COMMAND [ARG...]
    \\       ymir-server --trust DIR [command...]       (trust the working tree for this process)
    \\       ymir-server --trust-save DIR [command...]  (save trust for the working tree)
    \\
;

/// The first argument: a subcommand or a mode flag.
const Command = enum {
    script,
    @"fake-provider",
    @"provider-check",
    @"plugin-check",
    plugin,
    pool,
    vault,
    mcp,
    @"--mcp-stdio",
    antigravity,
    @"--run",
    @"--host",
    @"net-relay",
    update,
    @"--version",
    @"--help",
    @"-h",
    @"--trust",
    @"--trust-save",
};

const Invocation = ymir_server.settings.trust.Invocation;

/// A checked suffix: its trust options, and what the check read that the command reuses.
const Suffix = struct {
    invocation: Invocation = .{},
    /// The fake provider's options, with its replay files read once.
    fake: ?ymir_server.providers.cli.FakeArgs = null,
    /// The file operand of `script` or `provider-check`, read once with the command's own
    /// bound: the command runs on these bytes, not on a second read.
    operand: ?[]const u8 = null,
};

/// The file at `path` read with the bound that its command uses. A folder, a file that does
/// not read or a file at the bound is an argv error.
fn read_operand(
    arena: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    bytes_max: u32,
) error{OutOfMemory}!?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(bytes_max + 1)) catch |e|
        switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
}

/// Validate the entire suffix without starting it or granting consent. Each command owns
/// its option grammar, including where its state option may occur. Every error that the
/// arguments alone show is found here, before a save.
fn suffix(init: std.process.Init, args: []const []const u8) !?Suffix {
    if (args.len == 0) return .{};
    const print = @import("oneshot");
    const command = std.meta.stringToEnum(Command, args[0]) orelse {
        if (!print.wanted(args)) return null;
        _ = print.parse_all(args) catch return null;
        return .{};
    };
    const rest = args[1..];
    const arena = init.arena.allocator();
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const err = &discard.writer;
    const providers = ymir_server.providers.cli;
    switch (command) {
        .@"--trust", .@"--trust-save" => return null,
        .@"--version", .@"--help", .@"-h" => if (rest.len != 0) return null,
        .script => {
            if (rest.len == 0) return null;
            const source_max = ymir_server.script.SOURCE_MAX;
            const source = (try read_operand(arena, init.io, rest[0], source_max)) orelse
                return null;
            return .{ .operand = source };
        },
        .update => if (rest.len != 1 or std.meta.stringToEnum(
            ymir_server.update.Option,
            rest[0],
        ) == null) return null,
        .@"--run" => {
            const parsed = ymir_server.runner.process.valid_args(rest) orelse return null;
            return .{ .invocation = .{ .state = parsed.state } };
        },
        .@"--host" => {
            const parsed = (try ymir_server.host.serve.parse(arena, rest, err)) orelse return null;
            return .{ .invocation = .{ .state = parsed.state } };
        },
        .plugin => {
            const parsed = (try ymir_server.plugin.cli.parse(rest, err)) orelse return null;
            return .{ .invocation = .{ .state = parsed.state } };
        },
        .pool => {
            const parsed = (try ymir_server.cli.pool.parse(rest, err)) orelse return null;
            return .{ .invocation = .{ .state = parsed.state } };
        },
        .vault => {
            const parsed = (try ymir_server.vault.cli.parse(rest, err)) orelse return null;
            return .{ .invocation = .{ .state = parsed.state } };
        },
        .@"plugin-check" => {
            const parsed = (try ymir_server.plugin.check.parse(rest, err)) orelse return null;
            return .{ .invocation = .{ .state = parsed.state } };
        },
        .mcp => _ = ymir_server.mcp.cli.parse(rest) orelse return null,
        .@"--mcp-stdio" => if (rest.len != 1 or rest[0].len == 0) return null,
        .antigravity => if (!ymir_server.backend.usage.valid_args(rest)) return null,
        .@"provider-check" => {
            if (!providers.valid_check_args(rest)) return null;
            const json_max = ymir_server.providers.descriptor.JSON_BYTES_MAX;
            const text = (try read_operand(arena, init.io, rest[0], json_max)) orelse
                return null;
            return .{ .operand = text };
        },
        .@"fake-provider" => {
            const parsed = (try providers.parse_fake(arena, init.io, rest, err)) orelse return null;
            return .{ .fake = parsed };
        },
        .@"net-relay" => _ = ymir_server.sandbox.relay.parse(rest) orelse return null,
    }
    return .{};
}

/// The commands that print one text, take no argument and open no store.
fn prints_only(command: Command) bool {
    return switch (command) {
        .@"--version", .@"--help", .@"-h" => true,
        else => false,
    };
}

pub fn main(os_init: std.process.Init) !u8 {
    // First: no core files, no loader injection variables for children, no debugger in release.
    var hardened_io: ?std.Io.Threaded = null;
    defer if (hardened_io) |*threaded| threaded.deinit();
    const init = try ymir_server.harden.process_harden(os_init, &hardened_io);
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout_file.interface;
    defer out.flush() catch |flush_err| std.log.debug("main: stdout: {t}", .{flush_err});

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file = std.Io.File.stderr().writer(io, &stderr_buffer);
    const err = &stderr_file.interface;
    defer err.flush() catch |flush_err| std.log.debug("main: stderr: {t}", .{flush_err});
    // Every command but --version, --help and -h opens a store; these three need none.
    var command = if (args.len > 1) std.meta.stringToEnum(Command, args[1]) else null;
    const needs_no_store = (args.len == 2 and command != null and prints_only(command.?)) or
        command == .@"--mcp-stdio" or command == .antigravity;
    const sqlite = ymir_server.sqlite;
    if (!needs_no_store and !sqlite.library_supported()) {
        try err.print("ymir-server: SQLite {s} is too old: " ++
            "ymir-server needs SQLite {s} or later. " ++
            "Update the system SQLite, or use a build that compiles SQLite in.\n", .{
            sqlite.library_version(),
            sqlite.LIBRARY_VERSION_MIN_TEXT,
        });
        return 1;
    }
    var granted: ?[]const u8 = null;
    var fake: ?ymir_server.providers.cli.FakeArgs = null;
    var operand: ?[]const u8 = null;
    var first: usize = 1;
    if (command == .@"--trust" or command == .@"--trust-save") {
        const scope: ymir_server.settings.trust.Scope =
            if (command == .@"--trust") .process else .save;
        const checked: Suffix = if (args.len <= 3) .{} else (try suffix(init, args[3..])) orelse {
            try err.writeAll(@embedFile("settings/trust_usage.txt"));
            return 2;
        };
        fake = checked.fake;
        operand = checked.operand;
        var options = checked.invocation;
        options.granted = &granted;
        const code = try ymir_server.settings.trust.run(init, scope, args[2..], options, err);
        if (code != 0 or args.len == 3) return code;
        first = 3;
        command = if (args.len > first) std.meta.stringToEnum(Command, args[first]) else null;
    }
    if (command == null and @import("oneshot").wanted(args[first..])) {
        return @import("oneshot").main_run_granted(init, args[first..], granted);
    }
    // A usage error goes to stderr; only an explicit `--help` or `-h` prints on stdout.
    if (command == null or command == .@"--trust" or command == .@"--trust-save" or
        (args.len != first + 1 and prints_only(command.?)))
    {
        try err.writeAll(USAGE);
        return 2;
    }
    const rest = args[first + 1 ..];
    const providers = ymir_server.providers.cli;
    switch (command.?) {
        .@"--trust", .@"--trust-save" => unreachable,
        .script => return ymir_server.script.run(init, rest, operand, out, err),
        .@"fake-provider" => return providers.fake_provider(init, rest, fake, out, err),
        .@"provider-check" => return providers.provider_check(init, rest, operand, out, err),
        .@"plugin-check" => return ymir_server.plugin.check.run(init, rest, out, err),
        .plugin => return ymir_server.plugin.cli.run(init, rest, out, err),
        .pool => return ymir_server.cli.pool.run(init, rest, out, err),
        .vault => return ymir_server.vault.cli.run(init, rest, out, err),
        .mcp => return ymir_server.mcp.cli.run(init, rest, out, err),
        .@"--mcp-stdio" => return ymir_server.backend.mcp_server.run_stdio_relay(io, rest, err),
        .antigravity => return ymir_server.backend.usage.run(init, rest, out, err),
        .@"--run" => return ymir_server.runner.process.run(init, rest, out, err, granted),
        .@"--host" => return ymir_server.host.serve.run(init, rest, out, err, granted),
        .@"net-relay" => return ymir_server.sandbox.relay.run(io, rest, err),
        .update => {
            const repo = ymir_server.release_repo;
            return ymir_server.update.run(init, rest, out, err, repo, ymir_server.version);
        },
        .@"--help", .@"-h" => {
            try out.writeAll(USAGE);
            return 0;
        },
        .@"--version" => {
            try out.print("ymir-server {s} build {s}\n", .{
                ymir_server.host.host.VERSION,
                ymir_server.build_id,
            });
            return 0;
        },
    }
}
