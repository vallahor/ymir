//! Failure diagnostics of the test engine: one bounded message that names the node path, the
//! checked field, and the expected and actual values. A check writes it; the test prints it.

const std = @import("std");
const ymui = @import("ymui");

pub const MESSAGE_MAX: u32 = 1024;

/// The checked property: a closed set, printed by its tag name.
pub const Field = enum(u8) {
    query,
    role,
    name,
    value,
    visible,
    focused,
    on,
    selected,
    disabled,
    expanded,
    tab_index,
    provenance,
    commands,
    hit_zones,
    tab_stops,
    a11y,
    damage,
    wakeups,
    duration,
    overshoot,
    reduce_motion,
    end_value,
    settle,
};

pub const Value = union(enum) {
    none,
    boolean: bool,
    text: []const u8,
    integer: i64,
    float: f64,
    role: ymui.a11y.Role,
    rect: ymui.metrics.Rect,

    pub fn format(v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (v) {
            .none => try w.writeAll("none"),
            .boolean => |b| try w.print("{}", .{b}),
            .text => |t| try w.print("\"{s}\"", .{t}),
            .integer => |i| try w.print("{d}", .{i}),
            .float => |f| try w.print("{d:.3}", .{f}),
            .role => |r| try w.print(".{t}", .{r}),
            .rect => |r| try w.print(
                "{{x={d}, y={d}, w={d}, h={d}}}",
                .{ r.x, r.y, r.width, r.height },
            ),
        }
    }
};

pub const Diagnostics = struct {
    buffer: [MESSAGE_MAX]u8 = undefined,
    len: u32 = 0,
    field: ?Field = null,
    failures: u32 = 0,
    truncated: bool = false,

    pub fn message(d: *const Diagnostics) []const u8 {
        return d.buffer[0..d.len];
    }

    /// Keeps the first failure's message and counts the rest.
    pub fn mismatch(
        d: *Diagnostics,
        path: []const u8,
        field: Field,
        expected: Value,
        actual: Value,
    ) void {
        d.failures += 1;
        if (d.failures > 1) return;
        d.field = field;
        var w: std.Io.Writer = .fixed(&d.buffer);
        w.print(
            "node \"{s}\": {t} expected {f}, actual {f}",
            .{ path, field, expected, actual },
        ) catch {
            d.truncated = true;
        };
        d.len = @intCast(w.end);
    }

    /// Prints the message for a person reading the test log.
    pub fn report(d: *const Diagnostics) void {
        if (d.failures == 0) return;
        std.debug.print("titan testing: {s}\n", .{d.message()});
    }
};

test "Diagnostics: names the path, field, expected and actual values" {
    var d: Diagnostics = .{};
    d.mismatch("column/check", .on, .{ .boolean = true }, .{ .boolean = false });
    d.mismatch("other", .name, .{ .text = "a" }, .{ .text = "b" });
    try std.testing.expectEqualStrings(
        "node \"column/check\": on expected true, actual false",
        d.message(),
    );
    try std.testing.expectEqual(2, d.failures);
    try std.testing.expectEqual(Field.on, d.field.?);
}
