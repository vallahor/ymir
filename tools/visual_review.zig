//! Generates deterministic offscreen GUI visual-review PNGs into `zig-out/visual-review/`.
//!
//!   zig build visual_review [-- --out DIR]
//!
//! Covers themes, glyph fallback (tofu), kit shapes, `--font-scale` (1.0x / 1.25x / 1.5x),
//! GUI role sizes, and 1x vs 2x Mocha diff captures without needing a live server.
const std = @import("std");
const safe_root = @import("safe_root");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const DEFAULT_OUT_DIR = "zig-out/visual-review";
const APP_FIXTURE = "ui/gui/testdata/app_fixture.json";
const TOFU_FIXTURE_NAME = ".tofu_fixture.json";

const USAGE =
    "usage: visual_review GUI_EXE [--out DIR]\n";

const TOFU_FIXTURE_JSON =
    \\{
    \\  "project": "ymir",
    \\  "sessions": [
    \\    {"id": "s_tofu", "title": "Glyph fallback & tofu check", "status": "idle"}
    \\  ],
    \\  "current": "s_tofu",
    \\  "snapshot": {
    \\    "snapshot_seq": 4,
    \\    "session": {"id": "s_tofu", "status": "idle", "last_seq": 4},
    \\    "items": [
    \\      {"id": "i_1", "kind": "user_message", "status": "completed",
    \\        "data": {"text": "Main | \u2b21 test \u2318 \ud55c\uad6d\uc5b4 \u10d0"}},
    \\      {"id": "i_2", "kind": "agent_message", "status": "completed",
    \\        "data": {"text": "Fallback: \u2b21 \u2318 \u2192\u2190 \u2211\u221e\u2248\nBox: \u250c\u2500\u2510 \u2514\u2500\u2518\nScripts: \ud55c\uad6d\uc5b4 \u65e5\u672c\u8a9e \u10d0\u10d1\u10d2"}}
    \\    ]
    \\  },
    \\  "diff": {"head": "main", "base": "main", "files": [
    \\    {"path": "ui/gui/paint.zig", "add": 12}
    \\  ]},
    \\  "disk_free": 16106127360
    \\}
    \\
;

const SourceKind = enum {
    gallery,
    app_fixture,
    tofu_fixture,
};

const CaptureSpec = struct {
    filename: []const u8,
    category: []const u8,
    description: []const u8,
    source: SourceKind,
    page: ?[]const u8 = null,
    size: []const u8 = "1280x800",
    scale: []const u8 = "1",
    font_scale: ?[]const u8 = null,
};

const CAPTURES = [_]CaptureSpec{
    .{
        .filename = "themes-gallery-1x.png",
        .category = "themes",
        .description = "Theme palette gallery (1x)",
        .source = .gallery,
        .page = "themes",
        .size = "1280x900",
        .scale = "1",
    },
    .{
        .filename = "themes-gallery-2x.png",
        .category = "themes",
        .description = "Theme palette gallery (2x HiDPI)",
        .source = .gallery,
        .page = "themes",
        .size = "1280x900",
        .scale = "2",
    },
    .{
        .filename = "shapes-canvas-1x.png",
        .category = "shapes",
        .description = "Canvas & vector shapes (1x)",
        .source = .gallery,
        .page = "canvas",
        .size = "1280x900",
        .scale = "1",
    },
    .{
        .filename = "shapes-elements-1x.png",
        .category = "shapes",
        .description = "Kit elements, badges & borders (1x)",
        .source = .gallery,
        .page = "elements",
        .size = "1280x900",
        .scale = "1",
    },
    .{
        .filename = "shapes-charts-1x.png",
        .category = "shapes",
        .description = "Charts & plots rendering (1x)",
        .source = .gallery,
        .page = "charts",
        .size = "1280x900",
        .scale = "1",
    },
    .{
        .filename = "tofu-glyphs-1x.png",
        .category = "tofu",
        .description = "OS font fallback & tofu check (hexagon, CJK, Georgian, math)",
        .source = .tofu_fixture,
        .size = "1280x800",
        .scale = "1",
    },
    .{
        .filename = "font-scale-100.png",
        .category = "font-scale",
        .description = "App fixture at --font-scale 100 (1.0x)",
        .source = .app_fixture,
        .size = "1280x800",
        .scale = "1",
        .font_scale = "100",
    },
    .{
        .filename = "font-scale-125.png",
        .category = "font-scale",
        .description = "App fixture at --font-scale 125 (1.25x)",
        .source = .app_fixture,
        .size = "1280x800",
        .scale = "1",
        .font_scale = "125",
    },
    .{
        .filename = "font-scale-150.png",
        .category = "font-scale",
        .description = "App fixture at --font-scale 150 (1.5x)",
        .source = .app_fixture,
        .size = "1280x800",
        .scale = "1",
        .font_scale = "150",
    },
    .{
        .filename = "roles-shell-1x.png",
        .category = "roles",
        .description = "GUI role sizes & shell layout (1x)",
        .source = .gallery,
        .page = "shell",
        .size = "1280x800",
        .scale = "1",
    },
    .{
        .filename = "roles-shell-2x.png",
        .category = "roles",
        .description = "GUI role sizes & shell layout (2x HiDPI)",
        .source = .gallery,
        .page = "shell",
        .size = "1280x800",
        .scale = "2",
    },
    .{
        .filename = "diff-mocha-1x.png",
        .category = "diff-ink",
        .description = "Mocha 1x app + diff panel (diff-size-changes-ink-px baseline)",
        .source = .app_fixture,
        .size = "1280x800",
        .scale = "1",
    },
    .{
        .filename = "diff-mocha-2x.png",
        .category = "diff-ink",
        .description = "Mocha 2x app + diff panel (diff-size-changes-ink-px comparison)",
        .source = .app_fixture,
        .size = "1280x800",
        .scale = "2",
    },
};

pub const Options = struct {
    gui_exe: []const u8,
    out_dir: []const u8 = DEFAULT_OUT_DIR,
};

pub const ParseOutcome = union(enum) {
    ok: Options,
    help,
    usage_error: []const u8,
};

const Flag = enum {
    help,
    out,
};

const FLAGS = std.StaticStringMap(Flag).initComptime(.{
    .{ "--help", .help },
    .{ "-h", .help },
    .{ "--out", .out },
});

pub fn parse_args(args: []const []const u8) ParseOutcome {
    if (args.len < 2) return .{ .usage_error = "missing GUI_EXE argument" };
    var gui_exe: ?[]const u8 = null;
    var out_dir: []const u8 = DEFAULT_OUT_DIR;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (FLAGS.get(arg)) |flag| {
            switch (flag) {
                .help => return .help,
                .out => {
                    if (i + 1 >= args.len) return .{ .usage_error = "missing value for --out" };
                    i += 1;
                    out_dir = args[i];
                },
            }
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) {
            return .{ .usage_error = "unknown option" };
        }
        if (gui_exe == null) {
            gui_exe = arg;
        } else {
            return .{ .usage_error = "unexpected extra positional argument" };
        }
    }
    const exe = gui_exe orelse return .{ .usage_error = "missing GUI_EXE argument" };
    return .{ .ok = .{ .gui_exe = exe, .out_dir = out_dir } };
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var out_buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writer(io, &err_buf);

    const args = try init.minimal.args.toSlice(arena);
    const opts = switch (parse_args(args)) {
        .ok => |o| o,
        .help => {
            try stdout.interface.writeAll(USAGE);
            try stdout.interface.flush();
            return 0;
        },
        .usage_error => |msg| {
            try stderr.interface.print("visual_review: {s}\n{s}", .{ msg, USAGE });
            try stderr.interface.flush();
            return 2;
        },
    };

    run_captures(arena, io, opts, &stdout.interface, &stderr.interface) catch |err| {
        try stderr.interface.print("visual_review: {s}\n", .{@errorName(err)});
        try stderr.interface.flush();
        return 1;
    };
    try stdout.interface.flush();
    return 0;
}

fn run_captures(
    arena: Allocator,
    io: Io,
    opts: Options,
    out: *Io.Writer,
    err_out: *Io.Writer,
) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, opts.out_dir);

    var isolated = try safe_root.IsolatedRoot.create(arena, io);
    defer isolated.deinit(arena, io);
    const env_cfg = isolated.env();

    const tofu_path = try std.fs.path.join(arena, &.{ opts.out_dir, TOFU_FIXTURE_NAME });
    try cwd.writeFile(io, .{ .sub_path = tofu_path, .data = TOFU_FIXTURE_JSON });
    defer cwd.deleteFile(io, tofu_path) catch |err| {
        err_out.print("visual_review: cleanup warning ({s}): {s}\n", .{
            tofu_path,
            @errorName(err),
        }) catch |write_err| std.debug.panic("stderr write failed: {s}", .{@errorName(write_err)});
    };

    try out.print("Visual review captures -> {s}/\n\n", .{opts.out_dir});

    for (CAPTURES) |spec| {
        const png_path = try std.fs.path.join(arena, &.{ opts.out_dir, spec.filename });
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(arena, opts.gui_exe);

        switch (spec.source) {
            .gallery => {
                try argv.append(arena, "--gallery");
                if (spec.page) |page| {
                    try argv.appendSlice(arena, &.{ "--page", page });
                }
            },
            .app_fixture => {
                try argv.appendSlice(arena, &.{ "--fixture", APP_FIXTURE });
            },
            .tofu_fixture => {
                try argv.appendSlice(arena, &.{ "--fixture", tofu_path });
            },
        }
        try argv.appendSlice(arena, &.{
            "--capture", png_path,
            "--size",    spec.size,
            "--scale",   spec.scale,
        });
        if (spec.font_scale) |fs| {
            try argv.appendSlice(arena, &.{ "--font-scale", fs });
        }

        const res = try safe_root.run_isolated(arena, io, env_cfg, .{ .argv = argv.items });
        const exited_ok = switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!exited_ok) {
            try err_out.print(
                "visual_review: capture failed for {s}\n{s}\n",
                .{ png_path, res.stderr },
            );
            return error.CaptureFailed;
        }

        const st = try cwd.statFile(io, png_path, .{});
        const kb = (st.size + 512) / 1024;
        try out.print(
            "  [{s:<10}] {s} ({d} KB) - {s}\n",
            .{ spec.category, png_path, kb, spec.description },
        );
    }

    try out.print(
        \\
        \\Commands:
        \\  Regenerate:         zig build visual_review
        \\  Open all (macOS):   open {s}/*.png
        \\  Headless themes:    zig build headless -- font_fallback themes_diff
        \\  TUI protocol tests: zig build test_tui -Dfilter="2027"
        \\                      zig build test_tui -Dfilter="Ctrl+Z"
        \\  Kitty manual check: zig build run -- tui
        \\                      (verify OSC 66 / mode 2027 wide graphemes, Shift+Enter, Ctrl+Z + fg)
        \\
    , .{opts.out_dir});
}

test "visual_review: parse_args handles defaults, --out, help, and errors" {
    const testing = std.testing;
    switch (parse_args(&.{ "visual_review", "zig-out/bin/ymir-gui" })) {
        .ok => |o| {
            try testing.expectEqualStrings("zig-out/bin/ymir-gui", o.gui_exe);
            try testing.expectEqualStrings(DEFAULT_OUT_DIR, o.out_dir);
        },
        else => return error.TestUnexpectedResult,
    }
    switch (parse_args(&.{ "visual_review", "ymir-gui", "--out", "tmp/out" })) {
        .ok => |o| {
            try testing.expectEqualStrings("ymir-gui", o.gui_exe);
            try testing.expectEqualStrings("tmp/out", o.out_dir);
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(ParseOutcome.help, parse_args(&.{ "visual_review", "--help" }));
    switch (parse_args(&.{"visual_review"})) {
        .usage_error => {},
        else => return error.TestUnexpectedResult,
    }
}
