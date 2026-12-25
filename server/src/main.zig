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
    \\       ymir-server prompts export|check|trust [--user|--project] [--root DIR] [--state DIR]
    \\       ymir-server workflow check [--all | PATH.zon...] [--fuzz N] [--seed S] [--report]
    \\       ymir-server pool [--state DIR] <action> [ARG...]
    \\       ymir-server storage-cleanup DIR [--prune-tools [DAYS]]
    \\       ymir-server usage [--window W] [--group G] [--scope S] [--project DIR] [--json]
    \\       ymir-server vault set|list|delete|grant|revoke|status [ARG...] (vault help)
    \\       ymir-server mcp ... (mcp --help)
    \\       ymir-server --mcp-stdio SOCKET
    \\       ymir-server antigravity usage
    \\       ymir-server --run --root DIR --session ID [--backend ymir|fake] [--cwd DIR] [--state DIR]
    \\       ymir-server --host [--listen unix:DIR] [--project DIR]... [--state DIR]
    \\       ymir-server acp [--state DIR] [--backend ymir|fake]
    \\       ymir-server update --check
    \\       ymir-server net-relay --socket PATH --listen HTTP_PORT,SOCKS_PORT -- COMMAND [ARG...]
    \\
;

/// The first argument: a subcommand or a mode flag.
const Command = enum {
    script,
    @"fake-provider",
    @"provider-check",
    @"plugin-check",
    plugin,
    prompts,
    workflow,
    pool,
    @"storage-cleanup",
    usage,
    vault,
    mcp,
    @"--mcp-stdio",
    antigravity,
    @"--run",
    @"--host",
    @"net-relay",
    acp,
    update,
    @"--version",
    @"--help",
    @"-h",
};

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
    const command = if (args.len > 1) std.meta.stringToEnum(Command, args[1]) else null;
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
    if (command == null and @import("oneshot").wanted(args[1..])) {
        return @import("oneshot").main_run(init, args[1..]);
    }
    // A usage error goes to stderr; only an explicit `--help` or `-h` prints on stdout.
    if (command == null or (args.len != 2 and prints_only(command.?))) {
        try err.writeAll(USAGE);
        return 2;
    }
    const rest = args[2..];
    const providers = ymir_server.providers.cli;
    switch (command.?) {
        .script => return ymir_server.script.run(init, rest, out, err),
        .@"fake-provider" => return providers.fake_provider(init, rest, out, err),
        .@"provider-check" => return providers.provider_check(init, rest, out, err),
        .@"plugin-check" => return ymir_server.plugin.check.run(init, rest, out, err),
        .plugin => return ymir_server.plugin.cli.run(init, rest, out, err),
        .prompts => return ymir_server.prompts.cli.run(init, rest, out, err),
        .workflow => return ymir_server.workflow.cli.run(init, rest, out, err),
        .pool => return ymir_server.cli.pool.run(init, rest, out, err),
        .@"storage-cleanup" => return ymir_server.cli.storage.run(init, rest, out, err),
        .usage => return ymir_server.cli.usage.run(init, rest, out, err),
        .vault => return ymir_server.vault.cli.run(init, rest, out, err),
        .mcp => return ymir_server.mcp.cli.run(init, rest, out, err),
        .@"--mcp-stdio" => return ymir_server.backend.mcp_server.run_stdio_relay(io, rest, err),
        .antigravity => return ymir_server.backend.usage.run(init, rest, out, err),
        .@"--run" => return ymir_server.runner.process.run(init, rest, out, err),
        .@"--host" => return ymir_server.host.serve.run(init, rest, out, err),
        .acp => return ymir_server.runner.acp_server.run(init, rest, out, err),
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
