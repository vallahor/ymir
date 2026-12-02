//! `ymir-server plugin ACTION [ARG...] [--root DIR] [--state DIR] [--global]`: the user's plugin
//! controls for one working tree (host.zig). `--root` is the working tree (default: the current
//! folder); `--state` the state root (default: YMIR_STATE_DIR, else the user's). `--global` makes
//! a trust, enable or disable for every working tree (consent.zig).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const paths = @import("../platform/paths.zig");
const Host = @import("host.zig");
const consent = @import("consent.zig");

const USAGE =
    \\usage: ymir-server plugin install DIR [--root DIR] [--state DIR]
    \\       ymir-server plugin trust|enable|disable ID [--root DIR] [--state DIR] [--global]
    \\       ymir-server plugin config ID JSON [--root DIR] [--state DIR]
    \\       ymir-server plugin inspect [--root DIR] [--state DIR]
    \\
;

const Action = enum { install, trust, enable, disable, config, inspect };
const Flag = enum { @"--root", @"--state" };
/// The flags with no value.
const Switch = enum { @"--global" };
/// The most positional arguments: `config ID JSON`.
const POSITIONAL_MAX = 3;

const Options = struct {
    positional: [POSITIONAL_MAX][]const u8,
    action: Action,
    root: []const u8,
    state: ?[]const u8,
    scope: consent.Scope,
};

pub const ParseError = Writer.Error;

pub fn parse(args: []const []const u8, err: *Writer) ParseError!?Options {
    var positional: [POSITIONAL_MAX][]const u8 = undefined;
    var count: usize = 0;
    var root_flag: []const u8 = ".";
    var state_flag: ?[]const u8 = null;
    var scope: consent.Scope = .project;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
        if (std.meta.stringToEnum(Switch, args[at])) |flag| {
            switch (flag) {
                .@"--global" => scope = .global,
            }
            continue;
        }
        if (std.meta.stringToEnum(Flag, args[at])) |flag| {
            if (at + 1 == args.len) return usage(err, "a flag needs a value");
            at += 1;
            switch (flag) {
                .@"--root" => root_flag = args[at],
                .@"--state" => state_flag = args[at],
            }
            continue;
        }
        if (count == POSITIONAL_MAX) return usage(err, "too many arguments");
        positional[count] = args[at];
        count += 1;
    }
    if (count == 0) return usage(err, "no action");
    const action = std.meta.stringToEnum(
        Action,
        positional[0],
    ) orelse return usage(err, "unknown action");
    const wanted: usize = switch (action) {
        .inspect => 1,
        .install, .trust, .enable, .disable => 2,
        .config => 3,
    };
    if (count != wanted) return usage(err, "wrong number of arguments");
    switch (action) {
        .trust, .enable, .disable => {},
        .install, .config, .inspect => if (scope == .global) {
            return usage(err, "--global goes with trust, enable or disable");
        },
    }
    return .{
        .positional = positional,
        .action = action,
        .root = root_flag,
        .state = state_flag,
        .scope = scope,
    };
}

/// Exit 0 when done, 1 when refused, 2 on a usage error.
pub fn run(init: std.process.Init, args: []const []const u8, out: *Writer, err: *Writer) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const options = (try parse(args, err)) orelse return 2;
    const positional = options.positional;
    const action = options.action;
    const state_flag = options.state;
    const root_flag = options.root;
    const root = paths.real_path(arena, io, root_flag) catch {
        try err.print("plugin: the root {s} does not resolve\n", .{root_flag});
        return 1;
    };
    const current = try paths.real_path(arena, io, ".");
    const folders = try paths.native_folders(arena, init.environ_map);
    const layout = try paths.state_layout(
        arena,
        .native,
        folders,
        paths.state_override(state_flag, init.environ_map),
        current,
    );
    std.Io.Dir.cwd().createDirPath(io, layout.root) catch {
        try err.print("plugin: the state folder {s} cannot be made\n", .{layout.root});
        return 1;
    };
    var host: Host = try .init(init.gpa, io, .{
        .plugins_dir = try layout.file(arena, .native, Host.PLUGINS_FOLDER),
        .store_path = try layout.file(arena, .native, consent.STORE_FILE),
        .root = root,
    });
    defer host.deinit();
    var refused: Host.Diagnostics = .{};
    const result = switch (action) {
        .install => host.install(arena, positional[1], &refused),
        .trust => host.set_in(arena, positional[1], .trust, options.scope, &refused),
        .enable => host.set_in(arena, positional[1], .enable, options.scope, &refused),
        .disable => host.set_in(arena, positional[1], .disable, options.scope, &refused),
        .config => host.configure(arena, positional[1], positional[2], &refused),
        .inspect => {
            try out.print("{s}\n", .{try host.inspect(arena)});
            return 0;
        },
    };
    result catch |failure| switch (failure) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| {
            try err.print("plugin {t}: {s}\n", .{
                action,
                try Host.describe(arena, refusal, refused),
            });
            return 1;
        },
    };
    try out.print("plugin {t}: done\n", .{action});
    return 0;
}

fn usage(err: *Writer, why: []const u8) ParseError!?Options {
    try err.print("plugin: {s}\n" ++ USAGE, .{why});
    return null;
}

// no reference test: git grep -n -i -E 'plugin.*(global|scope)|(global|scope).*plugin'
// a0301b53d -- src in /Users/vallahor/projects/odin/ymir finds none.
test "plugin flags: --global sets the global scope of trust, enable and disable only" {
    var buffer: [512]u8 = undefined;
    var err: Writer = .fixed(&buffer);
    const global = (try parse(&.{ "enable", "demo", "--global" }, &err)).?;
    try std.testing.expectEqual(consent.Scope.global, global.scope);
    try std.testing.expectEqual(Action.enable, global.action);
    const project = (try parse(&.{ "disable", "demo" }, &err)).?;
    try std.testing.expectEqual(consent.Scope.project, project.scope);
    try std.testing.expectEqual(null, try parse(&.{ "--global", "install", "/x" }, &err));
    try std.testing.expect(
        std.mem.find(u8, err.buffered(), "--global goes with trust, enable or disable") != null,
    );
    var config_buffer: [512]u8 = undefined;
    var config_err: Writer = .fixed(&config_buffer);
    const config = try parse(&.{ "config", "demo", "{}", "--global" }, &config_err);
    try std.testing.expectEqual(null, config);
    try std.testing.expect(std.mem.find(u8, config_err.buffered(), "--global goes with") != null);
    var inspect_buffer: [512]u8 = undefined;
    var inspect_err: Writer = .fixed(&inspect_buffer);
    try std.testing.expectEqual(null, try parse(&.{ "inspect", "--global" }, &inspect_err));
    try std.testing.expect(std.mem.find(u8, inspect_err.buffered(), "--global goes with") != null);
}

test "plugin flags: parse names its error set" {
    const Return = @typeInfo(@TypeOf(parse)).@"fn".return_type.?;
    try std.testing.expect(Return == ParseError!?Options);
}
