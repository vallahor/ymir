//! Frozen Diff header and file labels. Match by content; the two files can change order.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const a = @import("inspect.zig");
const ink = @import("glyph_ink.zig");

const Glyph = enum {
    changes,
    head,
    base,
    source_chevron,
    separator,
    base_chevron,
    collapse,
    stacked,
    split,
    wrap,
    whitespace,
    tree,
    notes,
    folder,
    name,
    notes_copy,
    notes_open,
    main_copy,
    main_open,
};
const Raster = struct { line: u8, width_px: u8, height_px: u8 };
const Spec = struct { em_pt: u8, one: Raster, two: Raster };
const SPECS = std.EnumArray(Glyph, Spec).init(.{
    .changes = spec(14, 18, 56, 14, 18, 111, 26),
    .head = spec(12, 19, 21, 9, 19, 43, 18),
    .base = spec(12, 20, 25, 9, 20, 50, 18),
    .source_chevron = spec(12, 23, 8, 4, 29, 14, 8),
    .separator = spec(12, 24, 7, 8, 30, 16, 16),
    .base_chevron = spec(12, 25, 8, 4, 31, 14, 8),
    .collapse = spec(14, 26, 6, 10, 23, 14, 20),
    .stacked = spec(14, 27, 12, 12, 24, 24, 24),
    .split = spec(14, 28, 12, 12, 25, 24, 24),
    .wrap = spec(14, 29, 11, 11, 26, 24, 22),
    .whitespace = spec(14, 30, 10, 10, 27, 18, 21),
    .tree = spec(14, 31, 12, 12, 28, 24, 24),
    .notes = spec(14, 37, 55, 10, 37, 111, 19),
    .folder = spec(14, 52, 23, 14, 52, 47, 26),
    .name = spec(14, 53, 61, 11, 53, 122, 21),
    .notes_copy = spec(12, 45, 12, 12, 45, 22, 22),
    .notes_open = spec(12, 46, 10, 12, 46, 18, 22),
    .main_copy = spec(12, 59, 12, 12, 59, 22, 22),
    .main_open = spec(12, 60, 10, 12, 60, 18, 22),
});
fn spec(em: u8, l1: u8, w1: u8, h1: u8, l2: u8, w2: u8, h2: u8) Spec {
    return .{
        .em_pt = em,
        .one = .{ .line = l1, .width_px = w1, .height_px = h1 },
        .two = .{ .line = l2, .width_px = w2, .height_px = h2 },
    };
}

const Point = ymui.metrics.Point;
const Center = struct { target: Point, offset: Point };

fn center(x: f32, y: f32, dx: f32, dy: f32) Center {
    return .{ .target = .{ .x = x, .y = y }, .offset = .{ .x = dx, .y = dy } };
}

fn control(g: Glyph, one: bool) ?Center {
    return switch (g) {
        .source_chevron => if (one) center(1426.5, 81, 31.5, 0) else center(906.5, 81, 31.5, 0.5),
        .separator => if (one) center(1507, 81, 0.5, 0) else center(986, 81, 0, 0.5),
        .base_chevron => if (one) center(1545, 81, 17, 0) else center(1023.5, 81, 17, 0.5),
        .collapse => if (one) center(1766, 81, 0, -1) else center(1246, 81, 0, -0.5),
        .stacked => if (one) center(1794, 81, 0, 0) else center(1274, 81, 0, 0),
        .split => if (one) center(1816, 81, 0, 0) else center(1296, 81, 0, 0),
        .wrap => if (one) center(1844, 81, 0.5, -0.5) else center(1324, 81, 0, 0),
        .whitespace => if (one) center(1872, 81, 0, 0) else center(1352, 81, 0, -0.75),
        .tree => if (one) center(1900, 81, 0, 0) else center(1380, 81, 0, -0.5),
        .notes_copy => if (one) center(1497, 114, 0, 0) else center(976, 114, 0, 0.5),
        .notes_open => if (one) center(1521, 114, 0, 0) else center(1000, 114, 0, 0.5),
        .main_copy => if (one) center(1527, 166, 0, 0) else center(1006, 166, 0, 0),
        .main_open => if (one) center(1551, 166, 0, 0) else center(1030, 166, 0, 0),
        else => null,
    };
}

const Mark = struct { box: a.Rect, em_pt: f32, target: ?Point = null };
const Marks = std.EnumArray(Glyph, ?Mark);

fn matches(ctx: *const a.Context, cmd: ymui.command.Command, glyph: Glyph) bool {
    const data = ctx.data.items[@backingInt(cmd.data)];
    const label: []const u8 = switch (glyph) {
        .changes => "Changes",
        .head => "feat",
        .base => "main",
        .notes => "notes.txt",
        .folder => "src/",
        .name => "main.odin",
        else => return data.file_icon == null and data.icon == switch (glyph) {
            .collapse => ymui.command.Icon.collapse_all,
            .stacked => .stacked,
            .split => .split,
            .wrap => .wrap,
            .whitespace => .whitespace,
            .tree => .tree,
            .source_chevron, .base_chevron => .chevron_down,
            .separator => .arrow_right,
            .main_copy, .notes_copy => .copy,
            .main_open, .notes_open => .file,
            else => unreachable,
        },
    };
    return data.icon == .none and std.mem.eql(u8, ctx.event_text(cmd.kind.text.text), label);
}

fn find(
    d: *const a.Driver,
    ctx: *const a.Context,
    glyph: Glyph,
    area: ?a.Rect,
    after: ?Mark,
) ?Mark {
    const region = area orelse return null;
    var found: ?Mark = null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.z != 0 or cmd.data == .none) continue;
        if (!region.contains(cmd.box.center())) continue;
        if (after) |m| if (cmd.box.x < m.box.x + m.box.width) continue;
        if (!matches(ctx, cmd, glyph)) continue;
        if (found) |m| if (m.box.x <= cmd.box.x) continue;
        const data = ctx.data.items[@backingInt(cmd.data)];
        const scale = d.inner.scale;
        const sized = d.inner.fonts.sized(data.role, scale.density * scale.ui);
        const size: f32 = @floatFromInt(sized.pixels);
        // An icon's drawn square is distinct from the font size of its encoding text.
        found = .{ .box = cmd.box, .em_pt = size / scale.density };
    }
    return found;
}

fn set_target(marks: *Marks, g: Glyph, box: ?a.Rect) void {
    const button = box orelse return;
    var m = marks.get(g) orelse return;
    if (!button.contains(m.box.center())) return;
    m.target = button.center();
    marks.set(g, m);
}

fn before(left: ?Mark, right: ?Mark) bool {
    const l = left orelse return false;
    const r = right orelse return false;
    return l.box.x + l.box.width <= r.box.x;
}

fn report(r: *a.Report, image: gui.png.Image, marks: Marks) void {
    @setEvalBranchQuota(40000);
    inline for (comptime std.meta.tags(Glyph).*) |g| {
        const s = comptime SPECS.get(g);
        const m = marks.get(g);
        const name = "diff-size-" ++ @tagName(g);
        const rect = if (m) |v| ink.measure(image, v.box) else null;
        var buf: [24]u8 = undefined;
        const extent = if (rect) |v|
            std.mem.print(&buf, "{d}x{d}", .{ v.width, v.height }) catch unreachable
        else
            "missing";
        const raster = if (image.width == 1920) s.one else s.two;
        var expected: [24]u8 = undefined;
        const want = std.mem.print(&expected, "{d}x{d}", .{
            raster.width_px, raster.height_px,
        }) catch unreachable;
        r.string(name ++ "-ink-px", want, extent);
        switch (g) {
            .changes, .head, .base, .notes, .folder, .name => {
                r.number(name ++ "-font-pt", s.em_pt, if (m) |v| v.em_pt else null, 0);
            },
            else => {
                const want_center = control(g, image.width == 1920).?;
                const point = if (m) |v| v.target else null;
                const dx = if (point != null and rect != null)
                    rect.?.center_x_pt - point.?.x
                else
                    null;
                const dy = if (point != null and rect != null)
                    rect.?.center_y_pt - point.?.y
                else
                    null;
                r.number(name ++ "-center-x-pt", want_center.offset.x, dx, 0.5);
                r.number(name ++ "-center-y-pt", want_center.offset.y, dy, 0.5);
                var box_buf: [48]u8 = undefined;
                const box_size = if (m) |v| std.mem.print(
                    &box_buf,
                    "{d}x{d}",
                    .{ v.box.width, v.box.height },
                ) catch unreachable else "missing";
                r.string(name ++ "-box-pt", std.fmt.comptimePrint("{d}x{d}", .{
                    s.em_pt, s.em_pt,
                }), box_size);
            },
        }
    }
    const source = marks.get(.source_chevron);
    r.flag("diff-source-chevron-between-changes-head", before(marks.get(.changes), source) and
        before(source, marks.get(.head)));
    r.flag("diff-arrow-between-head-base", before(marks.get(.head), marks.get(.separator)) and
        before(marks.get(.separator), marks.get(.base)));
    r.flag("diff-chevron-after-base", before(marks.get(.base), marks.get(.base_chevron)));
}

pub fn inspect(r: *a.Report, d: *const a.Driver, ctx: *const a.Context, image: gui.png.Image) void {
    const bar = a.bounds(ctx, "diff_toolbar");
    var marks = Marks.initFill(null);
    const plain = .{ .changes, .head, .base } ++
        .{ .collapse, .stacked, .split, .wrap, .whitespace, .tree };
    inline for (plain) |g| marks.set(g, find(d, ctx, g, bar, null));
    const branches = .{ .source_chevron, .separator, .base_chevron };
    inline for (branches, .{ .changes, .head, .base }) |g, anchor| {
        if (marks.get(anchor)) |m| marks.set(g, find(d, ctx, g, bar, m));
    }
    inline for (
        .{ .source_chevron, .base_chevron, .collapse, .stacked, .split, .wrap, .whitespace, .tree },
        .{ "source", "base", "all", "stacked", "split", "wrap", "ws", "tree" },
    ) |g, tag| set_target(&marks, g, a.bounds(ctx, tag));
    // The branch separator is a bare glyph, not a button.
    if (marks.get(.separator)) |m| set_target(&marks, .separator, m.box);
    inline for (.{ "file_0", "file_1" }, .{ "0", "1" }) |tag, index| {
        const row = a.bounds(ctx, tag);
        inline for (
            .{ .notes, .name },
            .{ .notes_copy, .main_copy },
            .{ .notes_open, .main_open },
        ) |g, copy, open| if (find(d, ctx, g, row, null)) |m| {
            marks.set(g, m);
            marks.set(copy, find(d, ctx, copy, row, m));
            marks.set(open, find(d, ctx, open, row, m));
            set_target(&marks, copy, a.bounds(ctx, "copy_" ++ index));
            set_target(&marks, open, a.bounds(ctx, "open_" ++ index));
            if (g == .name) marks.set(.folder, find(d, ctx, .folder, row, null));
        };
    }
    report(r, image, marks);
}

// Read the four independent fields and the face from the frozen draw command. Do not use
// the expected sizes to construct its measured box or to select the candidate command.
const DrawError = error{ MissingLine, NoBox, NoFace, WrongGlyph, InvalidCharacter };

fn draw_mark(draw: []const u8, line_number: u8, label: ?[]const u8) DrawError!Mark {
    var lines = std.mem.tokenizeScalar(u8, draw, '\n');
    for (1..line_number) |_| _ = lines.next() orelse return error.MissingLine;
    var fields = std.mem.tokenizeScalar(u8, lines.next() orelse return error.MissingLine, ' ');
    var numbers: [4]f32 = undefined;
    for (&numbers) |*n| n.* = try std.fmt.parseFloat(f32, fields.next() orelse return error.NoBox);
    const Face = enum { Ui, Small, Icon_Sm, Icon_Md };
    const face = std.meta.stringToEnum(Face, fields.next() orelse return error.NoFace) orelse
        return error.NoFace;
    if (label) |name| {
        const value = fields.next() orelse return error.WrongGlyph;
        if (!std.mem.eql(u8, std.mem.trim(u8, value, "\""), name)) return error.WrongGlyph;
    }
    return .{
        .box = a.box(numbers[0], numbers[1], numbers[2], numbers[3]),
        .em_pt = switch (face) {
            .Ui, .Icon_Md => 14,
            .Small, .Icon_Sm => 12,
        },
    };
}

pub fn reference_control() (gui.png.Error || DrawError || error{TestExpectedEqual})!void {
    const gpa = std.testing.allocator;
    inline for (.{ "1x/", "" }, .{ true, false }) |prefix, one| {
        const draw = @embedFile("../reference/" ++ prefix ++ "draw.txt");
        var image = try gui.png.decode(gpa, @embedFile("../reference/" ++ prefix ++ "scene.png"));
        defer image.deinit(gpa);
        var marks = Marks.initFill(null);
        for (std.meta.tags(Glyph)) |g| {
            const s = SPECS.get(g);
            const label: ?[]const u8 = switch (g) {
                .source_chevron, .base_chevron => "<Chevron_Down>",
                .separator => "<Arrow_Right>",
                else => null,
            };
            var m = try draw_mark(draw, if (one) s.one.line else s.two.line, label);
            if (control(g, one)) |c| m.target = c.target;
            marks.set(g, m);
        }
        var r: a.Report = .{ .region = .diff };
        report(&r, image, marks);
        try std.testing.expectEqual(0, r.failed);
        const strip = a.box(260, 32, if (one) 1116 else 596, 32);
        const main = try draw_mark(draw, 8, "Main");
        const centerline: f32 = if (one) -0.5 else 0;
        try std.testing.expectEqual(centerline, ink.center_offset(image, strip, main.box).?);
        // The reference has no center launcher. Its right launcher is not on Main's centerline.
        const right = a.box(if (one) 1378 else 858, 32, 540, 32);
        const plus = try draw_mark(draw, 10, "<Plus>");
        try std.testing.expectEqual(-2, ink.center_offset(image, right, plus.box).?);
    }
}
