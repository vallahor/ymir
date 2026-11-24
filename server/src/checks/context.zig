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

/// The bytes that end a location token in a text.
const SEPARATORS = " \t\n\r\"'`<>[]{},;|=";

/// The read check of a codemode run: its refusal text for a call, or "" when it may run.
pub const ScriptGate = struct {
    context: *anyopaque,
    check: *const fn (
        context: *anyopaque,
        arena: Allocator,
        name: []const u8,
        args_json: []const u8,
        number: u32,
    ) Allocator.Error![]const u8,
};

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
        const window = try window_of(
            scratch,
            io,
            cwd,
            gate,
            null,
            item.path,
            location,
            windows.items,
        ) orelse continue;
        windows.appendAssumeCapacity(window);
    }
    const shown = try source_block(scratch, &windows);
    if (shown.len > 0) {
        out.shrinkRetainingCapacity(std.mem.trimEnd(u8, out.items, &std.ascii.whitespace).len);
        try out.appendSlice(arena, "\n\n");
        try out.appendSlice(arena, shown);
    }
}

/// The block for the first LOCATIONS_MAX distinct locations that `text` names in files under
/// `cwd` (PATH:LINE[:COL] or PATH(LINE...); "" when no window shows. A location past the end
/// of its file takes its place and shows nothing.
pub fn of_text(
    arena: Allocator,
    io: std.Io,
    cwd: []const u8,
    script_gate: ?ScriptGate,
    text: []const u8,
) Allocator.Error![]const u8 {
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const Place = struct { label: []const u8, path: []const u8, line: u32 };
    var places_storage: [LOCATIONS_MAX]Place = undefined;
    var places = std.ArrayList(Place).initBuffer(&places_storage);
    var tokens = std.mem.tokenizeAny(u8, text, SEPARATORS);
    next: while (places.items.len < LOCATIONS_MAX) {
        const token = std.mem.trimStart(u8, tokens.next() orelse break, "(");
        const place = place_of(token) orelse continue;
        const full = try std.fs.path.resolveAlloc(scratch, &.{ cwd, place.label });
        const real = paths.real_path(scratch, io, full) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        const path = report.rel(real, cwd);
        if (std.fs.path.isAbsolute(path)) continue;
        const info = std.Io.Dir.cwd().statFile(io, real, .{}) catch continue;
        if (info.kind != .file) continue;
        for (places.items) |known| {
            if (known.line == place.line and std.mem.eql(u8, known.path, path)) continue :next;
        }
        places.appendAssumeCapacity(.{ .label = place.label, .path = path, .line = place.line });
    }
    var storage: [LOCATIONS_MAX]Window = undefined;
    var windows = std.ArrayList(Window).initBuffer(&storage);
    for (places.items) |place| {
        const window = try window_of(
            scratch,
            io,
            cwd,
            .none,
            script_gate,
            place.label,
            place.line,
            windows.items,
        ) orelse continue;
        windows.appendAssumeCapacity(window);
    }
    return arena.dupe(u8, try source_block(scratch, &windows));
}

/// PATH:LINE[:COL] or PATH(LINE...: the first split whose path is not empty and whose line is
/// a number above 0.
fn place_of(token: []const u8) ?struct { label: []const u8, line: u32 } {
    for (1..token.len) |split| {
        if (token[split] != ':' and token[split] != '(') continue;
        var end = split + 1;
        while (end < token.len and std.ascii.isDigit(token[end])) end += 1;
        if (end == split + 1) continue;
        const line = std.fmt.parseInt(u32, token[split + 1 .. end], 10) catch 0;
        if (line > 0) return .{ .label = token[0..split], .line = line };
    }
    return null;
}

/// HEAD and the windows, merged where they overlap or touch, at most BYTES_MAX bytes; "" when
/// no window shows.
fn source_block(scratch: Allocator, windows: *std.ArrayList(Window)) Allocator.Error![]const u8 {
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
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(scratch, HEAD);
    for (windows.items) |window| {
        if (!try render(scratch, &text, window)) break;
    }
    return if (text.items.len > HEAD.len) text.items else "";
}

fn window_of(
    scratch: Allocator,
    io: std.Io,
    cwd: []const u8,
    gate: Gate,
    script_gate: ?ScriptGate,
    label: []const u8,
    location: u32,
    known: []const Window,
) Allocator.Error!?Window {
    const full = try std.fs.path.resolveAlloc(scratch, &.{ cwd, label });
    const real = paths.real_path(scratch, io, full) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const path = report.rel(real, cwd);
    if (std.fs.path.isAbsolute(path)) return null;
    if (try report.read_refusal(scratch, gate, real) != null) return null;
    if (script_gate) |script| {
        const args = try std.json.Stringify.valueAlloc(scratch, .{ .path = real }, .{});
        if ((try script.check(script.context, scratch, "read", args, 0)).len > 0) return null;
    }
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
