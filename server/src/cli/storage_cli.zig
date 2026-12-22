//! `ymir-server storage-cleanup DIR`: one bounded round that folds the write-ahead logs of the
//! ended runs and sessions of the project at DIR into their databases.

const std = @import("std");
const Writer = std.Io.Writer;
const gui_ops = @import("../host/gui_ops.zig");
const paths = @import("../platform/paths.zig");
const store = @import("../store/store.zig");

const USAGE = "usage: ymir-server storage-cleanup DIR\n";

/// Exit 0: the round ended. 1: DIR is not a project, or a database failed. 2: usage.
pub fn run(
    init: std.process.Init,
    args: []const [:0]const u8,
    out: *Writer,
    err: *Writer,
) (std.mem.Allocator.Error || Writer.Error)!u8 {
    if (args.len != 1 or args[0].len == 0 or args[0][0] == '-') {
        try err.writeAll(USAGE);
        return 2;
    }
    return cleanup(init.io, init.arena.allocator(), args[0], out, err);
}

fn cleanup(
    io: std.Io,
    arena: std.mem.Allocator,
    dir: []const u8,
    out: *Writer,
    err: *Writer,
) (std.mem.Allocator.Error || Writer.Error)!u8 {
    const root = std.Io.Dir.cwd().realPathFileAlloc(io, dir, arena) catch |failure| {
        try err.print("ymir-server: cannot open {s}: {t}\n", .{ dir, failure });
        return 1;
    };
    const state = paths.project_file(arena, .native, root, .state) catch |failure| {
        try err.print("ymir-server: cannot use {s}: {t}\n", .{ dir, failure });
        return 1;
    };
    std.Io.Dir.cwd().access(io, state, .{}) catch |failure| {
        try err.print("ymir-server: {s} has no project state: {t}\n", .{ dir, failure });
        return 1;
    };
    var failed: u32 = 0;
    var left: u32 = 0;
    for ([_]store.Kind{ .run_session, .session }) |kind| {
        const result = gui_ops.reclaim_database_space(io, arena, kind, root, "", .{});
        try out.print(
            "{s}: {d} folded, {d} live, {d} busy, {d} failed, {d} left; " ++
                "{d} bytes came back\n",
            .{
                if (kind == .session) "sessions" else "runs",
                result.databases_compacted,
                result.databases_live,
                result.databases_busy,
                result.databases_failed,
                result.databases_left,
                result.reclaimed_bytes,
            },
        );
        failed += result.databases_failed;
        left += result.databases_left;
    }
    if (left > 0) try out.writeAll("Run the command again for the databases that are left.\n");
    return if (failed > 0) 1 else 0;
}

const testing = std.testing;

test "storage cleanup: the command folds ended runs and refuses a folder with no project" {
    var fixture: @import("../session/fold_test.zig").Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var out: Writer.Allocating = .init(arena);
    var err: Writer.Allocating = .init(arena);
    try testing.expectEqual(
        @as(u8, 1),
        try cleanup(testing.io, arena, fixture.root, &out.writer, &err.writer),
    );
    try testing.expectEqualStrings("", out.written());
    const path = try fixture.killed_run("r_1");
    const before = fixture.disk(path).total();
    try testing.expectEqual(
        @as(u8, 0),
        try cleanup(testing.io, arena, fixture.root, &out.writer, &err.writer),
    );
    const text = try arena.print(
        "runs: 1 folded, 0 live, 0 busy, 0 failed, 0 left; {d} bytes came back\n" ++
            "sessions: 0 folded, 0 live, 0 busy, 0 failed, 0 left; 0 bytes came back\n",
        .{before - fixture.disk(path).total()},
    );
    try testing.expectEqualStrings(text, out.written());
}
