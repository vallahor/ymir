//! ymir-tui. For now the checks of the renderer: `--inspect-events` prints each input event on
//! its own line, to check what the terminal sends and how the parser reads it; `--gallery`
//! draws the ymui gallery on the terminal; `--bench` draws the gallery off screen at 200 × 60
//! cells and prints the cost of a frame.

const std = @import("std");
const tui = @import("tui");
const ymui = @import("ymui");

pub const panic = std.debug.FullPanic(tui.tty.panic);

const USAGE = "usage: ymir-tui --inspect-events | --gallery | --bench\n";
const READ_BYTES_MAX = 4096;
/// The frames of the bench after the first one.
const BENCH_FRAMES = 200;
const BENCH_COLS = 200;
const BENCH_ROWS = 60;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--inspect-events")) {
        try inspect_events(init.gpa, init.io);
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--gallery")) {
        try gallery(init.gpa, init.io, init.environ_map);
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "--bench")) {
        try bench(init.gpa, init.io);
        return 0;
    }
    var stderr_buffer: [256]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &stderr_buffer);
    try stderr.interface.writeAll(USAGE);
    try stderr.interface.flush();
    return 2;
}

/// Draw the gallery until Ctrl+C.
fn gallery(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !void {
    const depth = tui.diff.depth_from_environment(
        environ.get("NO_COLOR"),
        environ.get("COLORTERM"),
        environ.get("TERM"),
        environ.get("TERM_PROGRAM"),
    );
    var renderer: tui.renderer.Renderer = undefined;
    try renderer.init(gpa, io, 1, 1, .{ .depth = depth });
    defer renderer.deinit();
    try renderer.open_terminal(.{});
    try renderer.probe();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.gallery.Gallery = .{};
    try tui.renderer.run(&renderer, ctx, &screen);
}

/// The cost of a gallery frame at 200 × 60 cells, off screen: the first frame, frames with one
/// toggle changed, and a frame with no change. Build is the elements and the Clay layout.
fn bench(gpa: std.mem.Allocator, io: std.Io) !void {
    var renderer: tui.renderer.Renderer = undefined;
    try renderer.init(gpa, io, BENCH_COLS, BENCH_ROWS, .{});
    defer renderer.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: ymui.gallery.Gallery = .{};

    var stdout_buffer: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    const out = &stdout.interface;
    try out.print("tui bench: gallery {d}x{d} cells, {t} build\n", .{ BENCH_COLS, BENCH_ROWS, @import("builtin").mode });

    const first_ns = try timed_frame(io, ctx, &renderer, &screen);
    try out.print("first frame: {d} bytes, {d} cells, build {d} us, paint {d} us, diff {d} us\n", .{
        renderer.last.bytes,
        renderer.last.cells,
        (first_ns - renderer.last.paint_ns - renderer.last.diff_ns) / 1000,
        renderer.last.paint_ns / 1000,
        renderer.last.diff_ns / 1000,
    });
    var bytes: u64 = 0;
    var build_ns: u64 = 0;
    var paint_ns: u64 = 0;
    var diff_ns: u64 = 0;
    for (0..BENCH_FRAMES) |_| {
        screen.wrap = !screen.wrap;
        const total_ns = try timed_frame(io, ctx, &renderer, &screen);
        bytes += renderer.last.bytes;
        build_ns += total_ns - renderer.last.paint_ns - renderer.last.diff_ns;
        paint_ns += renderer.last.paint_ns;
        diff_ns += renderer.last.diff_ns;
    }
    try out.print("one toggle changed, mean of {d}: {d} bytes, build {d} us, paint {d} us, diff {d} us\n", .{
        BENCH_FRAMES,
        bytes / BENCH_FRAMES,
        build_ns / BENCH_FRAMES / 1000,
        paint_ns / BENCH_FRAMES / 1000,
        diff_ns / BENCH_FRAMES / 1000,
    });
    _ = try timed_frame(io, ctx, &renderer, &screen);
    try out.print("no change: {d} bytes\n", .{renderer.last.bytes});
    try out.flush();
}

fn timed_frame(io: std.Io, ctx: *ymui.Context, renderer: *tui.renderer.Renderer, screen: *ymui.gallery.Gallery) !u64 {
    const started = std.Io.Timestamp.now(io, .awake);
    _ = try ymui.renderer.run_frame(ctx, renderer, screen);
    const ended = std.Io.Timestamp.now(io, .awake);
    return @intCast(@max(started.durationTo(ended).toNanoseconds(), 0));
}

/// Print the events until Ctrl+C or q.
fn inspect_events(gpa: std.mem.Allocator, io: std.Io) !void {
    var terminal: tui.tty.Tty = undefined;
    try terminal.open(.{});
    defer terminal.close();
    var parser = tui.input.Parser.init();
    defer parser.deinit(gpa);
    var events: ymui.EventList = .empty;
    defer events.deinit(gpa);

    try terminal.write("event inspector: Ctrl+C or q quits\r\n");
    try append_size(gpa, &terminal, &events);
    var read_buffer: [READ_BYTES_MAX]u8 = undefined;
    var line_buffer: [512]u8 = undefined;
    // One pass per wake, until the user quits.
    while (true) {
        const now_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        var timeout_ms: ?u32 = null;
        if (parser.deadline_ms()) |deadline| timeout_ms = @intCast(std.math.clamp(deadline - now_ms, 0, 1000));
        const ready = try terminal.wait(timeout_ms);
        const woke_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        if (ready.resize) try append_size(gpa, &terminal, &events);
        if (ready.input) {
            const count = try terminal.read(&read_buffer);
            try parser.feed(gpa, read_buffer[0..count], woke_ms, &events);
        }
        try parser.flush(gpa, woke_ms, &events);
        for (parser.take_replies()) |reply| {
            var w: std.Io.Writer = .fixed(&line_buffer);
            try write_reply(&w, reply);
            try w.writeAll("\r\n");
            try terminal.write(w.buffered());
        }
        var quit = false;
        for (events.events.items, 0..) |item, index| {
            var w: std.Io.Writer = .fixed(&line_buffer);
            events.describe(@intCast(index), &w) catch {};
            try terminal.write(w.buffered());
            try terminal.write("\r\n");
            if (is_quit(item.data)) quit = true;
        }
        events.clear();
        try terminal.flush();
        if (quit) return;
    }
}

fn append_size(gpa: std.mem.Allocator, terminal: *tui.tty.Tty, events: *ymui.EventList) !void {
    const size = try terminal.size();
    try events.append(gpa, .{ .resize = .{ .width = @floatFromInt(size.columns), .height = @floatFromInt(size.rows) } });
}

fn is_quit(data: ymui.event.Data) bool {
    const key = switch (data) {
        .key => |key| key,
        else => return false,
    };
    if (key.code != .codepoint) return false;
    if (key.codepoint == 'c' and key.mods.ctrl) return true;
    return key.codepoint == 'q' and @as(u8, @bitCast(key.mods)) == 0;
}

fn write_reply(w: *std.Io.Writer, reply: tui.input.Reply) std.Io.Writer.Error!void {
    switch (reply) {
        .primary_attributes => try w.writeAll("reply primary_attributes"),
        .mode_report => |report| try w.print("reply mode {d} state {d}", .{ report.mode, report.state }),
        .kitty_keyboard => |flags| try w.print("reply kitty_keyboard flags {d}", .{flags}),
        .cursor_position => |position| try w.print("reply cursor_position {d},{d}", .{ position.row, position.column }),
    }
}
