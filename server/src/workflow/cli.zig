//! `ymir-server workflow check [--all | PATH.zon...] [--fuzz N] [--seed S] [--report]`: the
//! deterministic workflow check of validate_fuzz.zig (no model, no process, no write). `--all`
//! checks every `.zon` in `.ymir/workflows/` and every bundled workflow.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const bundled = @import("bundled.zig");
const project_workflows = @import("project_workflows.zig");
const validate_fuzz = @import("validate_fuzz.zig");

const USAGE =
    \\usage: ymir-server workflow check [--all | PATH.zon...] [--fuzz N] [--seed S] [--report]
    \\
;

const Action = enum { check };
const Flag = enum { @"--fuzz", @"--seed" };
const Switch = enum { @"--all", @"--report" };

const Options = struct {
    all: bool = false,
    report: bool = false,
    check: validate_fuzz.Options = .{},
    paths: []const []const u8 = &.{},
};

fn usage(err: *Writer, why: []const u8) Writer.Error!?Options {
    try err.print("workflow: {s}\n{s}", .{ why, USAGE });
    return null;
}

fn parse(arena: Allocator, args: []const []const u8, err: *Writer) !?Options {
    if (args.len == 0) return usage(err, "no action");
    if (std.meta.stringToEnum(Action, args[0]) == null) return usage(err, "unknown action");
    var options: Options = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    var at: usize = 1;
    while (at < args.len) : (at += 1) {
        const arg = args[at];
        if (std.meta.stringToEnum(Switch, arg)) |flag| {
            switch (flag) {
                .@"--all" => options.all = true,
                .@"--report" => options.report = true,
            }
            continue;
        }
        if (std.meta.stringToEnum(Flag, arg)) |flag| {
            if (at + 1 == args.len) return usage(err, "a flag needs a value");
            at += 1;
            switch (flag) {
                .@"--fuzz" => {
                    const count = std.fmt.parseInt(u32, args[at], 10) catch
                        return usage(err, "--fuzz needs a count");
                    if (count > validate_fuzz.FUZZ_RUNS_MAX) {
                        return usage(err, "--fuzz exceeds maximum");
                    }
                    options.check.fuzz_runs = count;
                },
                .@"--seed" => options.check.seed = std.fmt.parseInt(u64, args[at], 0) catch
                    return usage(err, "--seed needs a number"),
            }
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) return usage(err, "unknown argument");
        try paths.append(arena, arg);
    }
    if (options.all == (paths.items.len > 0)) return usage(err, "give --all or paths, not both");
    options.paths = paths.items;
    return options;
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The `.zon` workflows of the project, sorted; none when the folder does not exist.
fn project_paths(arena: Allocator, io: std.Io) ![]const []const u8 {
    const dir_name = project_workflows.WORKFLOWS_REL_DIR;
    var dir = std.Io.Dir.cwd().openDir(io, dir_name, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var list: std.ArrayList([]const u8) = .empty;
    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, project_workflows.WORKFLOW_ZON_EXT)) continue;
        try list.append(arena, try std.fs.path.join(arena, &.{ dir_name, entry.name }));
    }
    std.mem.sort([]const u8, list.items, {}, less_than);
    return list.items;
}

/// Exit 0 when every workflow passes, 1 when one fails, 2 on a usage error.
pub fn run(init: std.process.Init, args: []const []const u8, out: *Writer, err: *Writer) !u8 {
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const io = init.io;
    const options = (try parse(arena, args, err)) orelse return 2;
    var checked: u32 = 0;
    var failed: u32 = 0;
    const paths = if (options.all) try project_paths(arena, io) else options.paths;
    for (paths) |path| {
        var report = try validate_fuzz.check_file(gpa, io, path, options.check);
        defer report.deinit(gpa);
        try report.write(out, options.report);
        checked += 1;
        failed += @intFromBool(!report.passed());
    }
    if (options.all) {
        for (bundled.ENTRIES) |entry| {
            const name = try std.fmt.allocPrint(arena, "bundled:{s}", .{entry.name});
            var report = try validate_fuzz.check_workflow(
                gpa,
                name,
                entry.source,
                null,
                options.check,
            );
            defer report.deinit(gpa);
            try report.write(out, options.report);
            checked += 1;
            failed += @intFromBool(!report.passed());
        }
    }
    try out.print("workflow check: {d} checked, {d} failed\n", .{ checked, failed });
    return if (failed == 0) 0 else 1;
}
