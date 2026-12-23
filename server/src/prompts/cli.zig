//! `ymir-server prompts ACTION [--user|--project] [--root DIR] [--state DIR]`: the prompt files of
//! the user and the project (overrides.zig). `--root` is the project (default: the current
//! folder); `--state` the state root that holds the approvals (default: the user's).
const std = @import("std");
const Writer = std.Io.Writer;
const consent = @import("../plugin/consent.zig");
const overrides = @import("overrides.zig");
const paths = @import("../platform/paths.zig");
const texts = @import("texts.zig");

const USAGE =
    \\usage: ymir-server prompts export [--user|--project] [--root DIR]
    \\       ymir-server prompts check [--user|--project] [--root DIR]
    \\       ymir-server prompts trust [--root DIR] [--state DIR]
    \\
;

const Action = enum { @"export", check, trust };
const Flag = enum { @"--root", @"--state" };
const Switch = enum { @"--user", @"--project" };

const Options = struct {
    action: Action,
    /// Null: the user's files for `export`, both for `check`.
    tier: ?overrides.Tier = null,
    root: []const u8 = ".",
    state: ?[]const u8 = null,
};

fn parse(args: []const []const u8, err: *Writer) Writer.Error!?Options {
    if (args.len == 0) return usage(err, "no action");
    var options: Options = .{
        .action = std.meta.stringToEnum(Action, args[0]) orelse return usage(err, "unknown action"),
    };
    var at: usize = 1;
    while (at < args.len) : (at += 1) {
        if (std.meta.stringToEnum(Switch, args[at])) |flag| {
            if (options.tier != null) return usage(err, "one of --user and --project");
            if (options.action == .trust) return usage(err, "trust is for the project's files");
            options.tier = switch (flag) {
                .@"--user" => .user,
                .@"--project" => .project,
            };
            continue;
        }
        const flag = std.meta.stringToEnum(Flag, args[at]) orelse
            return usage(err, "unknown argument");
        if (at + 1 == args.len) return usage(err, "a flag needs a value");
        at += 1;
        switch (flag) {
            .@"--root" => options.root = args[at],
            .@"--state" => options.state = args[at],
        }
    }
    return options;
}

/// Exit 0 when done, 1 when refused, 2 on a usage error.
pub fn run(init: std.process.Init, args: []const []const u8, out: *Writer, err: *Writer) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const options = (try parse(args, err)) orelse return 2;
    const root = paths.real_path(arena, io, options.root) catch {
        try err.print("prompts: the root {s} does not resolve\n", .{options.root});
        return 1;
    };
    const folders = try paths.native_folders(arena, init.environ_map);
    const layout = try paths.state_layout(
        arena,
        .native,
        folders,
        paths.state_override(options.state, init.environ_map),
        try paths.real_path(arena, io, "."),
    );
    const sources: overrides.Sources = .{
        .root = root,
        .home = folders.home,
        .store_path = try layout.file(arena, .native, consent.STORE_FILE),
    };
    switch (options.action) {
        .@"export" => {
            const tier = options.tier orelse .user;
            return write_defaults(arena, io, sources, tier, out, err);
        },
        .check => {
            var refused = false;
            for (std.enums.values(overrides.Tier)) |tier| {
                if (options.tier != null and options.tier.? != tier) continue;
                switch (try overrides.check(arena, io, sources, tier)) {
                    .ok => |found| try out.print("prompts check: {t}: {d} texts\n", .{
                        tier,
                        found.len,
                    }),
                    .refused => |why| {
                        try err.print("prompts check: {s}\n", .{why});
                        refused = true;
                    },
                }
            }
            return @intFromBool(refused);
        },
        .trust => {
            std.Io.Dir.cwd().createDirPath(io, layout.root) catch {
                try err.print("prompts: the state folder {s} cannot be made\n", .{layout.root});
                return 1;
            };
            const outcome = overrides.trust(arena, io, sources) catch |failure| switch (failure) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try err.print("prompts trust: the approval store: {t}\n", .{failure});
                    return 1;
                },
            };
            switch (outcome) {
                .ok => |count| try out.print("prompts trust: {d} texts of {s}\n", .{ count, root }),
                .refused => |why| {
                    try err.print("prompts trust: {s}\n", .{why});
                    return 1;
                },
            }
            return 0;
        },
    }
}

/// Writes the embedded files. A file that exists stays: it can hold the person's texts.
fn write_defaults(
    arena: std.mem.Allocator,
    io: std.Io,
    sources: overrides.Sources,
    tier: overrides.Tier,
    out: *Writer,
    err: *Writer,
) !u8 {
    var kept = false;
    for (std.enums.values(texts.File)) |file| {
        const path = try overrides.path_of(arena, sources, tier, file);
        std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?) catch |failure| {
            try err.print("prompts export: {s}: {t}\n", .{ path, failure });
            return 1;
        };
        std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = path,
            .data = texts.source(file),
            .flags = .{ .exclusive = true },
        }) catch |failure| {
            try err.print("prompts export: {s}: {t}\n", .{ path, failure });
            if (failure != error.PathAlreadyExists) return 1;
            kept = true;
            continue;
        };
        try out.print("{s}\n", .{path});
    }
    return @intFromBool(kept);
}

fn usage(err: *Writer, why: []const u8) Writer.Error!?Options {
    try err.print("prompts: {s}\n" ++ USAGE, .{why});
    return null;
}
