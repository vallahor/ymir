//! Runs the native window scroll probe (ui/gui/window_scroll_probe.zig) in a private root and
//! checks that its timeline bitmap changes between the two phases. macOS only:
//!
//!   zig build gui_scroll_probe -Dgui -j1
//!   gui_scroll_probe OUTPUT/bin/gui-scroll-probe
//!
//! YMIR_SCRATCH names an absolute scratch folder; the root is a new folder in it. No host
//! connection: the test window drives its own SDL queue, and this runner only observes it. For
//! each phase the probe writes PHASE.ready with its window id and geometry; the runner captures
//! that window with screencapture and writes PHASE.ack. Exit 0 when the timeline changed, 1 when
//! a step failed, 2 on a usage error.
const std = @import("std");
const Io = std.Io;
const common = @import("gate/common.zig");

const USAGE = "usage: gui_scroll_probe gui-scroll-probe (YMIR_SCRATCH set)\n";
const PHASES = [_][]const u8{ "before", "after" };
/// The longest wait for the marker of one phase.
const PHASE_MS_MAX = 10_000;
/// The poll interval while the runner waits for a marker.
const POLL_MS = 20;
/// The longest wait for the probe to end after the last phase.
const EXIT_MS_MAX = 5_000;
/// The longest run of screencapture or sips.
const HELPER_SECONDS_MAX = 5;
/// The most probe stderr that the runner keeps.
const METRICS_BYTES_MAX = 16 << 20;

/// The probe's window and the timeline viewport in it, from a PHASE.ready marker.
const Geometry = struct {
    w: u32,
    h: u32,
    x: u32,
    y: u32,
    vw: u32,
    vh: u32,
};

const Marker = struct {
    window: []const u8,
    geometry: Geometry,
};

/// "WINDOW W H X Y VW VH\n" with WINDOW a number that does not start with 0, or null.
fn parse_marker(text: []const u8) ?Marker {
    if (!std.mem.endsWith(u8, text, "\n")) return null;
    var fields = std.mem.splitScalar(u8, text[0 .. text.len - 1], ' ');
    const window = fields.next() orelse return null;
    if (window.len == 0 or window[0] == '0' or !all_digits(window)) return null;
    var numbers: [6]u32 = undefined;
    for (&numbers) |*n| {
        const field = fields.next() orelse return null;
        if (field.len == 0 or !all_digits(field)) return null;
        n.* = std.fmt.parseInt(u32, field, 10) catch return null;
    }
    if (fields.next() != null) return null;
    return .{ .window = window, .geometry = .{
        .w = numbers[0],
        .h = numbers[1],
        .x = numbers[2],
        .y = numbers[3],
        .vw = numbers[4],
        .vh = numbers[5],
    } };
}

fn all_digits(text: []const u8) bool {
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

const BitmapError = error{ UnexpectedBitmapLayout, BadGeometry };

const Layout = struct { offset: usize, w: usize, h: usize };

/// The pixel offset and size of a top-down 32-bit BMP (sips writes this layout on macOS).
fn layout(data: []const u8, g: Geometry) BitmapError!Layout {
    if (data.len < 30 or !std.mem.eql(u8, data[0..2], "BM")) return error.UnexpectedBitmapLayout;
    const offset = std.mem.readInt(u32, data[10..14], .little);
    const w = std.mem.readInt(i32, data[18..22], .little);
    const h = std.mem.readInt(i32, data[22..26], .little);
    const planes = std.mem.readInt(u16, data[26..28], .little);
    const bits = std.mem.readInt(u16, data[28..30], .little);
    if (w != g.w or h >= 0 or -h < g.h or planes != 1 or bits != 32) {
        return error.UnexpectedBitmapLayout;
    }
    const width: usize = @intCast(w);
    const height: usize = @intCast(-h);
    if (offset + width * height * 4 > data.len) return error.UnexpectedBitmapLayout;
    return .{ .offset = offset, .w = width, .h = height };
}

/// The pixels of the timeline viewport whose RGB differs between two captures. The capture
/// holds the title bar; the drawable is aligned to the bottom of the window.
fn timeline_diff(a: []const u8, b: []const u8, g: Geometry) BitmapError!u32 {
    const la = try layout(a, g);
    const lb = try layout(b, g);
    if (la.w != lb.w or la.h != lb.h or g.vw == 0 or g.vh == 0) return error.BadGeometry;
    if (g.x + g.vw > la.w or g.y + g.vh > g.h) return error.BadGeometry;
    var changed: u32 = 0;
    for (g.y..g.y + g.vh) |y| {
        const row = ((la.h - g.h + y) * la.w + g.x) * 4;
        for (0..g.vw) |x| {
            const p = row + x * 4;
            const pa = a[la.offset + p ..][0..3];
            const pb = b[lb.offset + p ..][0..3];
            if (!std.mem.eql(u8, pa, pb)) changed += 1;
        }
    }
    return changed;
}

const Probe = struct {
    arena: std.mem.Allocator,
    io: Io,
    output: common.Output,
    root: []const u8,
    project: []const u8,
    exe: []const u8,

    /// The probe's argv, or a helper's, in an empty environment with the private root.
    fn clean(p: Probe, tail: []const []const u8) ![]const []const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(p.arena, &.{
            "/usr/bin/env",
            "-i",
            "PATH=/usr/bin:/bin",
            try p.arena.print("HOME={s}/home", .{p.root}),
            try p.arena.print("TMPDIR={s}/tmp", .{p.root}),
            try p.arena.print("YMIR_STATE_DIR={s}/state", .{p.root}),
            "SDL_MAC_BACKGROUND_APP=1",
            "SDL_WINDOW_ACTIVATE_WHEN_SHOWN=0",
        });
        try argv.appendSlice(p.arena, tail);
        return argv.items;
    }

    fn write(p: Probe, dir: []const u8, name: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(p.io, .{
            .sub_path = try common.join(p.arena, &.{ dir, name }),
            .data = data,
        });
    }

    /// Runs the phases and the bitmap comparison; returns why it failed, or null.
    fn drive(
        p: Probe,
        child: *std.process.Child,
        stderr: *Io.File.MultiReader,
    ) !?[]const u8 {
        var markers: [PHASES.len]?Marker = @splat(null);
        for (PHASES, &markers) |phase, *kept| {
            const text = try p.wait_marker(stderr, phase) orelse
                return try p.arena.print("probe exited before {s}", .{phase});
            if (text.len == 0) return try p.arena.print("phase timeout: {s}", .{phase});
            var status = try p.arena.print("capture unavailable: {s}", .{text});
            if (parse_marker(text)) |marker| {
                // The probe obtains this ID from its own NSWindow, never a window list.
                const png = try p.arena.print("{s}.png", .{phase});
                const r = try common.run(p.arena, p.io, try p.clean(&.{
                    "/usr/sbin/screencapture", "-x", "-o", "-l", marker.window, png,
                }), .{ .cwd = p.root, .timeout_seconds = HELPER_SECONDS_MAX });
                if (r.ok()) kept.* = marker;
                status = try p.arena.print("pid={d} window={s} {s}", .{
                    child.id.?,
                    marker.window,
                    if (r.ok()) "captured" else r.stderr,
                });
            }
            try p.output.print("{s}: {s}\n", .{ phase, status });
            try p.write(p.root, try p.arena.print("{s}.log", .{phase}), status);
            try p.write(p.project, try p.arena.print("{s}.ack", .{phase}), "");
        }
        if (!try drain(p.io, stderr, EXIT_MS_MAX)) return "native probe did not complete";
        const term = try child.wait(p.io);
        if (!term.eql(.success)) return "native probe did not complete";
        const before = markers[0] orelse return "window capture unavailable; see phase logs";
        const after = markers[1] orelse return "window capture unavailable; see phase logs";
        if (!std.mem.eql(u8, before.window, after.window) or
            !std.meta.eql(before.geometry, after.geometry))
        {
            return "capture window changed";
        }
        // Compare decoded bitmaps, not PNG metadata or compression.
        var bitmaps: [PHASES.len][]const u8 = undefined;
        for (PHASES, &bitmaps) |phase, *bitmap| {
            const bmp = try p.arena.print("{s}.bmp", .{phase});
            const r = try common.run(p.arena, p.io, try p.clean(&.{
                "/usr/bin/sips",                        "-s",    "format", "bmp",
                try p.arena.print("{s}.png", .{phase}), "--out", bmp,
            }), .{ .cwd = p.root, .timeout_seconds = HELPER_SECONDS_MAX });
            if (!r.ok()) return r.stderr;
            const path = try common.join(p.arena, &.{ p.root, bmp });
            bitmap.* = switch (try common.read_file(p.arena, p.io, Io.Dir.cwd(), path)) {
                .ok => |data| data,
                .failed => |why| return why,
            };
        }
        const g = after.geometry;
        const changed = timeline_diff(bitmaps[0], bitmaps[1], g) catch |err| switch (err) {
            error.UnexpectedBitmapLayout => return "unexpected bitmap layout",
            error.BadGeometry => return "the timeline geometry is outside the capture",
        };
        const result = try p.arena.print("timeline_rgb_changed={d}/{d}", .{ changed, g.vw * g.vh });
        try p.output.print("{s}\n", .{result});
        try p.write(p.root, "bitmap.log", try p.arena.print("{s}\n", .{result}));
        if (changed == 0) return "unchanged timeline bitmap";
        return null;
    }

    /// The text of PROJECT/PHASE.ready once it ends with a newline; "" at the phase timeout;
    /// null when the probe ended first.
    fn wait_marker(p: Probe, stderr: *Io.File.MultiReader, phase: []const u8) !?[]const u8 {
        const ready_name = try p.arena.print("{s}.ready", .{phase});
        const ready = try common.join(p.arena, &.{ p.project, ready_name });
        const start = Io.Timestamp.now(p.io, .awake);
        while (start.untilNow(p.io, .awake).toMilliseconds() < PHASE_MS_MAX) {
            if (!try poll(stderr, POLL_MS)) return null;
            const text = try common.read_or_null(p.arena, p.io, Io.Dir.cwd(), ready) orelse
                continue;
            if (std.mem.endsWith(u8, text, "\n")) return text;
        }
        return "";
    }
};

/// Reads the probe's stderr for up to ms; false once the probe closed it (it ended).
fn poll(stderr: *Io.File.MultiReader, ms: i64) !bool {
    stderr.fill(1, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch |err|
        switch (err) {
            error.Timeout => return true,
            error.EndOfStream => return false,
            else => |e| return e,
        };
    if (stderr.reader(0).bufferedLen() > METRICS_BYTES_MAX) return error.StreamTooLong;
    return true;
}

/// Reads the probe's stderr to its end; false when it is still open after ms.
fn drain(io: Io, stderr: *Io.File.MultiReader, ms: i64) !bool {
    const start = Io.Timestamp.now(io, .awake);
    while (start.untilNow(io, .awake).toMilliseconds() < ms) {
        if (!try poll(stderr, POLL_MS)) return true;
    }
    return false;
}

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
    const root = common.private_root(arena, io, scratch, "sw") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RootUnavailable => {
            try output.print_err("gui_scroll_probe: no private root in {s}\n", .{scratch});
            return 1;
        },
    };
    try output.print("receipt {s}\n", .{root});
    for ([_][]const u8{ "home", "tmp", "state", "project" }) |name| {
        try Io.Dir.cwd().createDirPath(io, try common.join(arena, &.{ root, name }));
    }
    const probe: Probe = .{
        .arena = arena,
        .io = io,
        .output = output,
        .root = root,
        .project = try common.join(arena, &.{ root, "project" }),
        .exe = exe,
    };
    var child = try std.process.spawn(io, .{
        .argv = try probe.clean(&.{exe}),
        .cwd = .{ .path = probe.project },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer child.kill(io);
    var streams: Io.File.MultiReader.Buffer(1) = undefined;
    var stderr: Io.File.MultiReader = undefined;
    stderr.init(init.gpa, io, streams.toStreams(), &.{child.stderr.?});
    defer stderr.deinit();

    const failure = try probe.drive(&child, &stderr);
    const metrics = stderr.reader(0).buffered();
    try probe.write(root, "metrics.log", metrics);
    try output.print("{s}\n", .{metrics});
    if (failure) |why| {
        try output.print_err("gui_scroll_probe: {s}\n", .{why});
        return 1;
    }
    return 0;
}

test "scroll probe reads the marker and counts the changed timeline pixels" {
    // no reference test: build tool moved from tools/gui_scroll_probe.lua;
    // proof: gui_scroll_probe-lua.txt vs gui_scroll_probe-zig.txt in the lane's run folder
    const m = parse_marker("14701 4 3 1 1 2 2\n").?;
    try std.testing.expectEqualStrings("14701", m.window);
    const geometry: Geometry = .{ .w = 4, .h = 3, .x = 1, .y = 1, .vw = 2, .vh = 2 };
    try std.testing.expectEqual(geometry, m.geometry);
    try std.testing.expectEqual(null, parse_marker("014701 4 3 1 1 2 2\n"));
    try std.testing.expectEqual(null, parse_marker("14701 4 3 1 1 2 2"));
    try std.testing.expectEqual(null, parse_marker("14701 4 3 1 1 2\n"));
    try std.testing.expectEqual(null, parse_marker("14701 4 3 1 1 2 2 9\n"));

    // A 4 x 4 top-down capture with a title bar row; the drawable is the bottom 3 rows.
    const header_len = 54;
    var a: [header_len + 4 * 4 * 4]u8 = @splat(0);
    a[0] = 'B';
    a[1] = 'M';
    std.mem.writeInt(u32, a[10..14], header_len, .little);
    std.mem.writeInt(i32, a[18..22], 4, .little);
    std.mem.writeInt(i32, a[22..26], -4, .little);
    std.mem.writeInt(u16, a[26..28], 1, .little);
    std.mem.writeInt(u16, a[28..30], 32, .little);
    var b = a;
    // Drawable row 1 is capture row 2; a change at x 1 is inside the viewport.
    b[header_len + (2 * 4 + 1) * 4] = 9;
    // The alpha byte is not compared.
    b[header_len + (3 * 4 + 2) * 4 + 3] = 9;
    // x 0 is outside the viewport.
    b[header_len + (2 * 4 + 0) * 4] = 9;
    try std.testing.expectEqual(1, try timeline_diff(&a, &b, m.geometry));
    var bad = a;
    std.mem.writeInt(u16, bad[28..30], 24, .little);
    try std.testing.expectError(error.UnexpectedBitmapLayout, timeline_diff(&bad, &b, m.geometry));
    var wide = m.geometry;
    wide.vw = 4;
    try std.testing.expectError(error.BadGeometry, timeline_diff(&a, &b, wide));
}
