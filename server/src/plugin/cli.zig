//! `ymir-server plugin ACTION [ARG...] [--root DIR] [--state DIR]`: the user's plugin controls
//! for one working tree (host.zig). `--root` is the working tree (default: the current folder);
//! `--state` the state root (default: YMIR_STATE_DIR, else the user's).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const paths = @import("../platform/paths.zig");
const Host = @import("host.zig");
const consent = @import("consent.zig");

const USAGE =
    \\usage: ymir-server plugin install DIR [--root DIR] [--state DIR]
    \\       ymir-server plugin trust|enable|disable ID [--root DIR] [--state DIR]
    \\       ymir-server plugin config ID JSON [--root DIR] [--state DIR]
    \\       ymir-server plugin inspect [--root DIR] [--state DIR]
    \\
;

const Action = enum { install, trust, enable, disable, config, inspect };
const Flag = enum { @"--root", @"--state" };
/// The most positional arguments: `config ID JSON`.
const POSITIONAL_MAX = 3;

const Options = struct {
    positional: [POSITIONAL_MAX][]const u8,
    action: Action,
    root: []const u8,
    state: ?[]const u8,
};

pub const ParseError = Writer.Error;

pub fn parse(args: []const []const u8, err: *Writer) ParseError!?Options {
    var positional: [POSITIONAL_MAX][]const u8 = undefined;
    var count: usize = 0;
    var root_flag: []const u8 = ".";
    var state_flag: ?[]const u8 = null;
    var at: usize = 0;
    while (at < args.len) : (at += 1) {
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
    return .{ .positional = positional, .action = action, .root = root_flag, .state = state_flag };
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
        .trust => host.set(arena, positional[1], .trust, &refused),
        .enable => host.set(arena, positional[1], .enable, &refused),
        .disable => host.set(arena, positional[1], .disable, &refused),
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

test "plugin flags: parse names its error set" {
    const Return = @typeInfo(@TypeOf(parse)).@"fn".return_type.?;
    try std.testing.expect(Return == ParseError!?Options);
}
