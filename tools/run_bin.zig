//! Dispatches `zig build run -- [gui|tui|server] [args...]` to the installed binary in
//! `zig-out/bin` so GUI, TUI, server, and `libfff_c` always run side by side from one folder.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Target = enum {
    server,
    tui,
    gui,

    pub fn binary_name(self: Target) []const u8 {
        const ext = if (builtin.os.tag == .windows) ".exe" else "";
        return switch (self) {
            .server => "ymir-server" ++ ext,
            .tui => "ymir" ++ ext,
            .gui => "ymir-gui" ++ ext,
        };
    }
};

pub const Selection = struct {
    target: Target,
    forwarded: []const []const u8,
};

pub fn parse_selection(args: []const []const u8) Selection {
    if (args.len > 0) {
        if (std.meta.stringToEnum(Target, args[0])) |target| {
            return .{ .target = target, .forwarded = args[1..] };
        }
    }
    return .{ .target = .server, .forwarded = args };
}

fn write_stderr(io: Io, msg: []const u8) void {
    var buf: [512]u8 = undefined;
    var w = Io.File.stderr().writer(io, &buf);
    w.interface.writeAll(msg) catch return;
    w.interface.flush() catch return;
}

fn join_bin(arena: Allocator, bin_dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    const trimmed = std.mem.trimEnd(u8, bin_dir, "/\\");
    return std.fmt.allocPrint(arena, "{s}{c}{s}", .{ trimmed, sep, name });
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const raw_args = try init.minimal.args.toSlice(arena);
    if (raw_args.len < 2) {
        write_stderr(io, "run_bin: missing install bin directory\n");
        return 2;
    }

    const bin_dir = raw_args[1];
    const selection = parse_selection(raw_args[2..]);
    const exe_path = try join_bin(arena, bin_dir, selection.target.binary_name());

    Io.Dir.cwd().access(io, exe_path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            const msg = try std.fmt.allocPrint(
                arena,
                "run_bin: {s} is not installed (check -Dui=tui|gui|both)\n",
                .{exe_path},
            );
            write_stderr(io, msg);
            return 1;
        },
        else => {},
    };

    const argv = try arena.alloc([]const u8, 1 + selection.forwarded.len);
    argv[0] = exe_path;
    @memcpy(argv[1..], selection.forwarded);

    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |err| {
        const msg = try std.fmt.allocPrint(
            arena,
            "run_bin: failed to start {s}: {t}\n",
            .{ exe_path, err },
        );
        write_stderr(io, msg);
        return 1;
    };

    const term = child.wait(io) catch |err| {
        const msg = try std.fmt.allocPrint(
            arena,
            "run_bin: wait failed for {s}: {t}\n",
            .{ exe_path, err },
        );
        write_stderr(io, msg);
        return 1;
    };

    return switch (term) {
        .exited => |code| code,
        .signal => |sig| 128 +% @as(u8, @truncate(@backingInt(sig))),
        else => 1,
    };
}

test "run_bin: parse_selection routes gui, tui, server, and defaults bare flags to server" {
    const t = std.testing;
    const gui_sel = parse_selection(&.{ "gui", "--help" });
    try t.expectEqual(Target.gui, gui_sel.target);
    try t.expectEqual(@as(usize, 1), gui_sel.forwarded.len);
    try t.expectEqualStrings("--help", gui_sel.forwarded[0]);

    const tui_sel = parse_selection(&.{ "tui", "/repo" });
    try t.expectEqual(Target.tui, tui_sel.target);
    try t.expectEqual(@as(usize, 1), tui_sel.forwarded.len);
    try t.expectEqualStrings("/repo", tui_sel.forwarded[0]);

    const srv_sel = parse_selection(&.{ "server", "--version" });
    try t.expectEqual(Target.server, srv_sel.target);
    try t.expectEqual(@as(usize, 1), srv_sel.forwarded.len);
    try t.expectEqualStrings("--version", srv_sel.forwarded[0]);

    const bare_sel = parse_selection(&.{"--version"});
    try t.expectEqual(Target.server, bare_sel.target);
    try t.expectEqual(@as(usize, 1), bare_sel.forwarded.len);
    try t.expectEqualStrings("--version", bare_sel.forwarded[0]);

    const empty_sel = parse_selection(&.{});
    try t.expectEqual(Target.server, empty_sel.target);
    try t.expectEqual(@as(usize, 0), empty_sel.forwarded.len);
}
