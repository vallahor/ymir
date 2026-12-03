//! Runs the native frame pacing probe (ui/gui/window_pacing_probe.zig) in a private root:
//!
//!   zig build gui_pacing_probe -Dgui -j1
//!   gui_pacing_probe OUTPUT/bin/gui-pacing-probe
//!
//! YMIR_SCRATCH names an absolute scratch folder; the root is a new folder in it. The private
//! background window never receives OS input and does not connect to a host. The probe's stderr
//! goes to ROOT/pacing.log and to stdout. Exit 0 when the probe passed, 1 when it failed, 2 on a
//! usage error.
const std = @import("std");
const Io = std.Io;
const common = @import("gate/common.zig");

const USAGE = "usage: gui_pacing_probe gui-pacing-probe (YMIR_SCRATCH set)\n";
/// The longest run of the probe.
const PROBE_SECONDS_MAX = 10;

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const scratch = init.environ_map.get("YMIR_SCRATCH") orelse "";
    if (args.len != 2 or !std.fs.path.isAbsolute(scratch)) {
        try output.print_err(USAGE, .{});
        return 2;
    }
    // The build step passes the probe relative to the repository root; the probe runs in
    // ROOT/project, so it gets the absolute path.
    var exe: []const u8 = args[1];
    if (!std.fs.path.isAbsolute(exe)) {
        exe = try common.join(arena, &.{ try std.process.currentPathAlloc(io, arena), exe });
    }
    const root = common.private_root(arena, io, scratch, "pace") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RootUnavailable => {
            try output.print_err("gui_pacing_probe: no private root in {s}\n", .{scratch});
            return 1;
        },
    };
    const cwd = Io.Dir.cwd();
    for ([_][]const u8{ "tmp", "home", "state", "project" }) |name| {
        try cwd.createDirPath(io, try common.join(arena, &.{ root, name }));
    }
    try output.print("receipt {s}\n", .{root});
    const home = try arena.print("HOME={s}/home", .{root});
    const tmp = try arena.print("TMPDIR={s}/tmp", .{root});
    const state = try arena.print("YMIR_STATE_DIR={s}/state", .{root});
    const r = try common.run(arena, io, &.{
        "/usr/bin/env",             "-i",
        "PATH=/usr/bin:/bin",       home,
        tmp,                        state,
        "SDL_MAC_BACKGROUND_APP=1", "SDL_WINDOW_ACTIVATE_WHEN_SHOWN=0",
        exe,
    }, .{
        .cwd = try common.join(arena, &.{ root, "project" }),
        .timeout_seconds = PROBE_SECONDS_MAX,
    });
    try cwd.writeFile(io, .{
        .sub_path = try common.join(arena, &.{ root, "pacing.log" }),
        .data = r.stderr,
    });
    try output.print("{s}\n", .{r.stderr});
    if (!r.ok()) {
        try output.print_err("gui_pacing_probe: {s}\n", .{r.failure orelse "pacing probe failed"});
        return 1;
    }
    return 0;
}
