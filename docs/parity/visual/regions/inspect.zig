//! Report independent measurements from the production frame, including absent elements.
const std = @import("std");
const ymui = @import("ymui");
const gui = @import("gui");
pub const Driver = ymui.testing.Driver(gui.window.Renderer);
pub const App = @import("ymir_app").App;
pub const Context = ymui.Context;
pub const Rect = ymui.metrics.Rect;
pub const Region = enum { tabs, bubble, work, rich, sidebar, diff };

pub fn bounds(ctx: *const Context, tag: []const u8) ?Rect {
    const id = ctx.find_tag(tag) orelse return null;
    return ctx.box_of(id);
}

pub fn box(x: f32, y: f32, w: f32, h: f32) Rect {
    return .{ .x = x, .y = y, .width = w, .height = h };
}

pub const Report = struct {
    region: Region,
    failed: u16 = 0,
    checked: u16 = 0,

    fn line(r: *Report, name: []const u8, want: []const u8, actual: []const u8, tol: f32, ok: bool) void {
        // Quote text at the output edge: pasted text and rendered snippets can contain tabs.
        std.debug.print("REG\t{t}\t{s}\t{q}\t{d}\t{q}\t{s}\n", .{
            r.region, name, want, tol, actual, if (ok) "pass" else "fail",
        });
        r.checked += 1;
        if (!ok) r.failed += 1;
    }

    pub fn rect(r: *Report, name: []const u8, want: Rect, got: ?Rect, tol: f32) void {
        var a: [96]u8 = undefined;
        var b: [96]u8 = undefined;
        const expected = format_rect(&a, want);
        const actual = got orelse return r.line(name, expected, "missing", tol, false);
        const ok = @abs(actual.x - want.x) <= tol and @abs(actual.y - want.y) <= tol and
            @abs((actual.x + actual.width) - (want.x + want.width)) <= tol and
            @abs((actual.y + actual.height) - (want.y + want.height)) <= tol;
        r.line(name, expected, format_rect(&b, actual), tol, ok);
    }

    pub fn number(r: *Report, name: []const u8, want: f32, got: ?f32, tol: f32) void {
        var a: [48]u8 = undefined;
        var b: [48]u8 = undefined;
        const expected = std.mem.print(&a, "{d:.3}", .{want}) catch unreachable;
        const actual = got orelse return r.line(name, expected, "missing", tol, false);
        const value = std.mem.print(&b, "{d:.3}", .{actual}) catch unreachable;
        r.line(name, expected, value, tol, @abs(actual - want) <= tol);
    }

    pub fn string(r: *Report, name: []const u8, want: []const u8, got: []const u8) void {
        r.line(name, want, got, 0, std.mem.eql(u8, want, got));
    }

    pub fn flag(r: *Report, name: []const u8, actual: bool) void {
        r.line(name, "true", if (actual) "true" else "false", 0, actual);
    }
};

fn format_rect(buf: *[96]u8, b: Rect) []const u8 {
    return std.mem.print(buf, "{d:.3},{d:.3},{d:.3},{d:.3}", .{ b.x, b.y, b.width, b.height }) catch unreachable;
}
