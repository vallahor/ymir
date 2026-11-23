//! Source windows for the first diagnostic locations in a failed check.
const std = @import("std");
const check_items = @import("../codemode/check_items.zig");
const paths = @import("../platform/paths.zig");
const report = @import("report.zig");
const Allocator = std.mem.Allocator;
const Gate = @import("../runner/agent.zig").Gate;

const LOCATIONS_MAX = 3;
const LINES_AROUND = 5;
const BYTES_MAX = 2048;
const LINE_BYTES_MAX = 200;
const FILE_BYTES_MAX = 8 << 20;
const HEAD = "Source at the failures:";

const Window = struct {
    path: []const u8,
    source: []const u8,
    location: u32,
    first: u32,
    last: u32,
};

pub fn append(arena: Allocator, io: std.Io, cwd: []const u8, gate: Gate, out: *std.ArrayList(u8)) Allocator.Error!void {
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const items = try check_items.parse(scratch, out.items);
    var storage: [LOCATIONS_MAX]Window = undefined;
    var windows = std.ArrayList(Window).initBuffer(&storage);
    for (items) |item| {
        if (windows.items.len == LOCATIONS_MAX) break;
        const location = std.math.cast(u32, item.line orelse continue) orelse continue;
        if (location == 0) continue;
        const window = try window_of(scratch, io, cwd, gate, item.path, location, windows.items) orelse continue;
        windows.appendAssumeCapacity(window);
    }
    var index: usize = 0;
    while (index < windows.items.len) {
        const window = &windows.items[index];
        for (index + 1..windows.items.len) |next| {
            const other = windows.items[next];
            if (!std.mem.eql(u8, window.path, other.path)) continue;
            if (window.first > other.last + 1 or other.first > window.last + 1) continue;
            window.first = @min(window.first, other.first);
            window.last = @max(window.last, other.last);
            _ = windows.orderedRemove(next);
            break;
        } else {
            index += 1;
        }
    }
    var block: std.ArrayList(u8) = .empty;
    try block.appendSlice(scratch, HEAD);
    for (windows.items) |window| {
        if (!try render(scratch, &block, window)) break;
    }
    if (block.items.len > HEAD.len) {
        out.shrinkRetainingCapacity(std.mem.trimEnd(u8, out.items, &std.ascii.whitespace).len);
        try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, block.items);
    }
}

fn window_of(scratch: Allocator, io: std.Io, cwd: []const u8, gate: Gate, label: []const u8, location: u32, known: []const Window) Allocator.Error!?Window {
    const full = try std.fs.path.resolveAlloc(scratch, &.{ cwd, label });
    const real = paths.real_path(scratch, io, full) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const path = report.rel(real, cwd);
    if (std.fs.path.isAbsolute(path)) return null;
    if (try report.read_refusal(scratch, gate, real) != null) return null;
    var known_source: ?[]const u8 = null;
    for (known) |previous| {
        if (!std.mem.eql(u8, path, previous.path)) continue;
        if (previous.location == location) return null;
        known_source = previous.source;
    }
    const source = known_source orelse (try read_source(scratch, io, real)) orelse return null;
    const count: u32 = @intCast(1 + std.mem.countScalar(u8, source, '\n'));
    if (location > count) return null;
    return .{
        .path = path,
        .source = source,
        .location = location,
        .first = @max(1, location -| LINES_AROUND),
        .last = @min(count, location + LINES_AROUND),
    };
}

fn read_source(scratch: Allocator, io: std.Io, file: []const u8) Allocator.Error!?[]const u8 {
    const dir = std.Io.Dir.cwd();
    const info = dir.statFile(io, file, .{}) catch return null;
    if (info.kind != .file or info.size > FILE_BYTES_MAX) return null;
    const data = dir.readFileAlloc(io, file, scratch, .limited(FILE_BYTES_MAX)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (data.len == 0 or std.mem.findScalar(u8, data, 0) != null) return null;
    return if (std.mem.endsWith(u8, data, "\n")) data[0 .. data.len - 1] else data;
}

fn render(scratch: Allocator, block: *std.ArrayList(u8), window: Window) Allocator.Error!bool {
    var lines = std.mem.splitScalar(u8, window.source, '\n');
    for (1..window.first) |_| _ = lines.next();
    var body: std.ArrayList(u8) = .empty;
    var last = window.first - 1;
    for (window.first..window.last + 1) |number| {
        const line = std.mem.trimEnd(u8, lines.next().?, "\r");
        const row = try scratch.print("\n{d:>6}\t{s}{s}", .{
            number, line[0..@min(line.len, LINE_BYTES_MAX)],
            if (line.len > LINE_BYTES_MAX) "…" else "",
        });
        const label = try scratch.print("\n{s}:{d}-{d}", .{ window.path, window.first, number });
        if (block.items.len + label.len + body.items.len + row.len > BYTES_MAX) break;
        try body.appendSlice(scratch, row);
        last = @intCast(number);
    }
    if (last < window.first) return false;
    try block.print(scratch, "\n{s}:{d}-{d}{s}", .{ window.path, window.first, last, body.items });
    return last == window.last;
}
