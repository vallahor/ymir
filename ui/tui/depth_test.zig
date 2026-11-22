//! The C3 check: the same app frames at truecolor, 256 and 16 colors. Each frame goes through
//! the renderer off screen, and its bytes must equal a golden file: `testdata/NAME`. The golden
//! text writes ESC as `\e`, other control bytes as `\xNN`, and starts a line at each cursor move.

const std = @import("std");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");
const renderer_file = @import("renderer.zig");
const diff = @import("diff.zig");

const testing = std.testing;
const gpa = testing.allocator;
const wire = ymir_client.wire;
const App = ymir_app.App;
const Renderer = renderer_file.Renderer;

const COLS = 80;
const ROWS = 30;
/// Frames until the layout settles.
const SETTLE_FRAMES_MAX = 8;

/// An agent message with the markdown subset, a codemode call with its script and the server's
/// code spans of it, and the edit call it ran with its diff.
const snapshot_json =
    \\{"snapshot_seq":3,"session":{"id":"s_a","status":"idle","last_seq":3},
    \\ "items":[
    \\  {"id":"i_1","kind":"agent_message","status":"completed","data":{"text":
    \\   "## Plan\n- Run `zig build` **now**\n- see [docs](https://ziglang.org)"}},
    \\  {"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"codemode",
    \\   "args":{"code":"-- edit\nlocal n = 2\ntools.edit{path = \"a.zig\"}\n"},
    \\   "x-ymir/call_id":"c_1","x-ymir/highlight":[{"field":"args.code",
    \\   "spans":[[0,7,12],[8,5,1],[18,1,10],[26,4,5],[30,1,14],[38,7,8],[45,1,14]]}]}},
    \\  {"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"edit",
    \\   "args":{"path":"a.zig","oldText":"const a = 1;","newText":"const a = 2;"},
    \\   "parent":"i_2","x-ymir/call_id":"c_1/1"}}
    \\ ]}
;

/// The whole frame of the app at `depth`, as golden text.
fn frame_text(arena: std.mem.Allocator, depth: diff.Depth) ![]const u8 {
    var app: App = .init(gpa);
    defer app.deinit();
    const sessions = [_]wire.SessionSummary{.{ .id = "s_a", .status = .idle }};
    try app.set_sessions(&sessions);
    try app.set_current("s_a");
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, snapshot_json, options);
    try app.timeline.load(arena, snapshot);
    // The colors of one preset, whatever the default.
    app.take_setting(.{ .key = "theme", .value = .{ .string = "targino" } });
    var r: Renderer = undefined;
    try r.init(gpa, testing.io, COLS, ROWS, .{ .depth = depth });
    defer r.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var settled = false;
    for (0..SETTLE_FRAMES_MAX) |_| {
        const frame = try ymui.renderer.run_frame(ctx, &r, &app);
        if (frame.refresh == null) {
            settled = true;
            break;
        }
    }
    try testing.expect(settled);
    app.view.toggle_group(1);
    // The settled frame again, whole: on a blank front buffer, as after a resize.
    r.front.clear();
    r.clear_next = true;
    r.cursor = null;
    r.shape = null;
    _ = try ymui.renderer.run_frame(ctx, &r, &app);
    var out: std.Io.Writer.Allocating = .init(arena);
    try write_golden(&out.writer, r.output.written());
    return out.written();
}

fn write_golden(w: *std.Io.Writer, bytes: []const u8) !void {
    for (bytes, 0..) |byte, index| {
        if (byte == 0x1b and index > 0 and is_cursor_move(bytes[index..])) try w.writeByte('\n');
        switch (byte) {
            0x1b => try w.writeAll("\\e"),
            0x00...0x1a, 0x1c...0x1f, 0x7f => try w.print("\\x{x:0>2}", .{byte}),
            else => try w.writeByte(byte),
        }
    }
    try w.writeByte('\n');
}

/// `CSI row ; column H` at the start of `bytes`.
fn is_cursor_move(bytes: []const u8) bool {
    if (bytes.len < 3 or bytes[1] != '[') return false;
    for (bytes[2..]) |byte| {
        switch (byte) {
            '0'...'9', ';' => {},
            'H' => return true,
            else => return false,
        }
    }
    return false;
}

fn expect_frame(comptime name: []const u8, depth: diff.Depth) ![]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const actual = try frame_text(arena_state.allocator(), depth);
    try testing.expectEqualStrings(@embedFile("testdata/" ++ name), actual);
    return @embedFile("testdata/" ++ name);
}

/// Runs frames until the layout settles; true when some frame's bytes hold `needle`.
fn settle_holds(ctx: *ymui.Context, r: *Renderer, app: *App, needle: []const u8) !bool {
    var found = false;
    for (0..SETTLE_FRAMES_MAX) |_| {
        const frame = try ymui.renderer.run_frame(ctx, r, app);
        r.event_list.clear();
        if (std.mem.find(u8, r.output.written(), needle) != null) found = true;
        if (frame.refresh == null) return found;
    }
    return error.TestFrameNotSettled;
}

test "tui theme: the picker's preview changes the canvas color of the cells at once" {
    var app: App = .init(gpa);
    defer app.deinit();
    const sessions = [_]wire.SessionSummary{.{ .id = "s_a", .status = .idle }};
    try app.set_sessions(&sessions);
    try app.set_current("s_a");
    app.take_setting(.{ .key = "theme", .value = .{ .string = "catppuccin_mocha" } });
    var r: Renderer = undefined;
    try r.init(gpa, testing.io, COLS, ROWS, .{ .depth = .truecolor });
    defer r.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    // The canvas of Catppuccin Mocha (#1e1e2e), then of Targino (#121112).
    const mocha = "48;2;30;30;46m";
    const targino = "48;2;18;17;18m";
    try testing.expect(try settle_holds(ctx, &r, &app, mocha));
    app.palette.open_themes(&app.status);
    try r.event_list.append(gpa, .{ .key = .{ .code = .up } });
    try testing.expect(try settle_holds(ctx, &r, &app, targino));
    try testing.expectEqual(ymui.themes.ThemeId.targino, app.theme_shown.?);
    // Escape: the theme in force again.
    try r.event_list.append(gpa, .{ .key = .{ .code = .escape } });
    try testing.expect(try settle_holds(ctx, &r, &app, mocha));
}

/// True when `bytes` hold an SGR color of RGB or of the palette of 256.
fn has_set_color(bytes: []const u8) bool {
    const forms = [_][]const u8{ "38;2;", "48;2;", "38;5;", "48;5;" };
    for (forms) |form| {
        if (std.mem.find(u8, bytes, form) != null) return true;
    }
    return false;
}

test "tui theme: the terminal preset frames have only the terminal's own colors" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    // A terminal with no theme setting: its default is the terminal preset.
    app.status.host = .terminal;
    const sessions = [_]wire.SessionSummary{.{ .id = "s_a", .status = .idle }};
    try app.set_sessions(&sessions);
    try app.set_current("s_a");
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, snapshot_json, options);
    try app.timeline.load(arena, snapshot);
    var r: Renderer = undefined;
    try r.init(gpa, testing.io, COLS, ROWS, .{ .depth = .truecolor });
    defer r.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    // The timeline, then the theme picker with its selected row.
    for (0..SETTLE_FRAMES_MAX) |_| {
        const frame = try ymui.renderer.run_frame(ctx, &r, &app);
        try testing.expect(!has_set_color(r.output.written()));
        if (frame.refresh == null) break;
    }
    try testing.expectEqual(ymui.themes.ThemeId.terminal, app.theme_shown.?);
    app.palette.open_themes(&app.status);
    for (0..SETTLE_FRAMES_MAX) |_| {
        const frame = try ymui.renderer.run_frame(ctx, &r, &app);
        try testing.expect(!has_set_color(r.output.written()));
        if (frame.refresh == null) break;
    }
    // The selected row is in reverse video.
    var reverse = false;
    for (r.front.cells.slice().items(.style)) |style| {
        if (style.mods.reverse) reverse = true;
    }
    try testing.expect(reverse);
}

test "tui theme: a light preset keeps its text apart from its canvas at 16 colors" {
    for (std.enums.values(ymui.themes.ThemeId)) |id| {
        const chosen = ymui.themes.preset(id);
        if (chosen.tone != .light) continue;
        errdefer std.debug.print("{t}\n", .{id});
        const colors = chosen.colors;
        const canvas = base_16(colors.get(.background));
        try testing.expect(canvas != base_16(colors.get(.text)));
        try testing.expect(canvas != base_16(colors.get(.muted)));
        try testing.expect(canvas != base_16(colors.get(.strong)));
    }
}

/// The base color of 16 that a color of a theme falls to.
fn base_16(color: ymui.command.Rgba) u8 {
    const resolved = diff.resolve_color(.rgb(color.r, color.g, color.b), .palette_16);
    std.debug.assert(resolved.kind == .palette);
    return resolved.r;
}

test "tui depth: the app frames at truecolor" {
    const golden = try expect_frame("app_truecolor.txt", .truecolor);
    try testing.expect(std.mem.find(u8, golden, "38;2;") != null);
}

test "tui depth: the app frames at 256 colors have no truecolor" {
    const golden = try expect_frame("app_256.txt", .palette_256);
    try testing.expect(std.mem.find(u8, golden, "38;2;") == null);
    try testing.expect(std.mem.find(u8, golden, "38;5;") != null);
}

test "tui depth: the app frames at 16 colors have no truecolor and no palette of 256" {
    const golden = try expect_frame("app_16.txt", .palette_16);
    try testing.expect(std.mem.find(u8, golden, "38;2;") == null);
    try testing.expect(std.mem.find(u8, golden, "38;5;") == null);
    try testing.expect(std.mem.find(u8, golden, "48;5;") == null);
}
