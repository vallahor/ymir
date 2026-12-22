//! Layout lint of a drawn frame: the faults a person sees at a glance, found from the layout
//! boxes, the clips, the scroll containers and the accessible names. It reads the frame and
//! its context right after the frame, before the next one begins.

const std = @import("std");
const ymui = @import("ymui");

const Allocator = std.mem.Allocator;
const Context = ymui.Context;
const Frame = ymui.Frame;
const Id = ymui.Id;
const MeasureText = ymui.context.MeasureText;
const Rect = ymui.metrics.Rect;
const Role = ymui.a11y.Role;
const Size = ymui.metrics.Size;

pub const Rule = enum(u8) {
    /// A control or a text line outside a clip or the window, with no scroll that reaches it.
    outside,
    /// A text line cut at its side by a clip or the window: its end shows no "…".
    cut_text,
    /// Two controls of one layer share an area, and neither holds the other.
    overlap,
    /// A control or a Tab stop with no label and no text inside it.
    unnamed,
    /// A hit box under `HIT_SIDE_MIN` points on a side.
    small_target,
};

/// WCAG 2.2, success criterion 2.5.8 (Target Size, Minimum), in points.
pub const HIT_SIDE_MIN: f32 = 24;
/// The part of a line's height that a clip may take: the leading, not the ink.
const LINE_CUT_MAX: f32 = 0.3;
/// The ancestors that a walk visits.
const DEPTH_MAX: u32 = 256;

/// The window sizes of a sweep, in points: narrow, default and wide.
pub const SWEEP_SIZES = [_]Size{
    .{ .width = 600, .height = 420 },
    .{ .width = 1400, .height = 900 },
    .{ .width = 2200, .height = 1300 },
};

/// One accepted fault. Set at least one of `role` and `label`.
pub const Allow = struct {
    rule: Rule,
    role: ?Role = null,
    /// The start of the element's tag, or its whole name.
    label: []const u8 = "",
    /// Why the fault is correct here.
    reason: []const u8,

    fn takes(allow: Allow, fault: Fault) bool {
        std.debug.assert(allow.reason.len > 0);
        std.debug.assert(allow.role != null or allow.label.len > 0);
        if (allow.rule != fault.rule) return false;
        if (allow.role) |role| if (role != fault.role) return false;
        if (allow.label.len == 0) return true;
        return std.mem.startsWith(u8, fault.tag, allow.label) or
            std.mem.eql(u8, fault.name, allow.label);
    }
};

/// The accepted faults of every screen.
pub const ALLOW_DEFAULT = [_]Allow{.{
    .rule = .small_target,
    .role = .link,
    .reason = "WCAG 2.5.8 exempts a link in a line of text: the line height sets its size",
}};

pub const Options = struct {
    allow: []const Allow = &ALLOW_DEFAULT,
    /// The renderer's text measure: with it, a line wider than its box also counts as cut.
    measure: ?MeasureText = null,
};

pub const Fault = struct {
    rule: Rule,
    role: Role,
    tag: []const u8,
    name: []const u8,
    rect: Rect,
    /// The second control of an `overlap`.
    other: ?struct { tag: []const u8, name: []const u8, rect: Rect } = null,
    /// The part of an `outside` or a `cut_text` that is on the screen; null: nothing.
    shown: ?Rect = null,
    /// Where the element is declared.
    file: []const u8,
    line: u32,

    pub fn format(fault: Fault, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{t} {t} ", .{ fault.rule, fault.role });
        try write_label(w, fault.tag, fault.name, fault.rect);
        if (fault.other) |other| {
            try w.writeAll(" and ");
            try write_label(w, other.tag, other.name, other.rect);
        }
        if (fault.rule == .outside or fault.rule == .cut_text) {
            if (fault.shown) |shown|
                try w.print(" shows {d:.0},{d:.0} {d:.0}x{d:.0}", .{
                    shown.x, shown.y, shown.width, shown.height,
                })
            else
                try w.writeAll(" shows nothing");
        }
        try w.print(" ({s}:{d})", .{ std.fs.path.basename(fault.file), fault.line });
    }
};

fn write_label(
    w: *std.Io.Writer,
    tag: []const u8,
    name: []const u8,
    rect: Rect,
) std.Io.Writer.Error!void {
    if (tag.len > 0) try w.print("tag={s} ", .{tag});
    try w.print("\"{s}\" at {d:.0},{d:.0} {d:.0}x{d:.0}", .{
        name, rect.x, rect.y, rect.width, rect.height,
    });
}

/// The faults of one frame, in the arena of `check`.
pub const Report = struct {
    faults: []const Fault,
    /// The checked controls and text lines: zero shows a lint of an empty frame.
    controls: u32,
    texts: u32,
    allowed: u32,

    pub fn count(report: Report, rule: Rule) u32 {
        var total: u32 = 0;
        for (report.faults) |fault| total += @intFromBool(fault.rule == rule);
        return total;
    }
};

fn is_control(role: Role) bool {
    return switch (role) {
        .button,
        .toggle,
        .list_item,
        .segmented,
        .text_field,
        .link,
        .choice,
        .checkbox,
        .radio,
        .slider,
        .tab,
        .menu_item,
        .tree_item,
        => true,
        .none,
        .group,
        .text,
        .menu,
        .dialog,
        .heading,
        .image,
        .table,
        .row,
        .cell,
        .progress,
        .status,
        => false,
    };
}

const Control = struct {
    id: Id,
    role: Role,
    tag: []const u8,
    name: []const u8,
    rect: Rect,
    /// The part inside every clip and the window; null: nothing.
    shown: ?Rect,
    outside: bool,
};

pub fn check(
    arena: Allocator,
    frame: *const Frame,
    ctx: *const Context,
    options: Options,
) Allocator.Error!Report {
    var lint: Lint = .{ .arena = arena, .frame = frame, .ctx = ctx, .options = options };
    try lint.collect();
    for (lint.controls.values()) |*control| try lint.check_control(control);
    try lint.check_overlaps();
    const texts = try lint.check_texts();
    return .{
        .faults = lint.faults.items,
        .controls = @intCast(lint.controls.count()),
        .texts = texts,
        .allowed = lint.allowed,
    };
}

const Lint = struct {
    arena: Allocator,
    frame: *const Frame,
    ctx: *const Context,
    options: Options,
    controls: std.array_hash_map.Auto(Id, Control) = .empty,
    faults: std.ArrayList(Fault) = .empty,
    allowed: u32 = 0,

    /// An open modal takes the pointer and the keys: the layers below its own are inert, and
    /// the lint of their own page checks them.
    fn is_inert(lint: *const Lint, id: Id) bool {
        const tabs = &lint.ctx.tabs;
        if (tabs.trap_count == 0) return false;
        const declared = lint.ctx.ids.get(id) orelse return false;
        for (tabs.stops.items) |stop| {
            if (stop.trap != tabs.trap_count) continue;
            const modal = lint.ctx.ids.get(stop.id) orelse continue;
            return @backingInt(declared.layer) < @backingInt(modal.layer);
        }
        return false;
    }

    /// The controls and the Tab stops in the order of their declarations.
    fn collect(lint: *Lint) Allocator.Error!void {
        const ctx = lint.ctx;
        for (lint.frame.data) |data| {
            if (data.id == .none or !is_control(data.semantic)) continue;
            try lint.add_control(data.id, data.semantic, lint.frame.bytes(data.label));
        }
        for (ctx.tabs.stops.items) |stop| {
            if (lint.controls.contains(stop.id)) continue;
            var role: Role = .none;
            var name: []const u8 = "";
            for (lint.frame.data) |data| {
                if (data.id != stop.id) continue;
                if (role == .none) role = data.semantic;
                if (name.len == 0) name = lint.frame.bytes(data.label);
            }
            try lint.add_control(stop.id, role, name);
        }
        // A control with no label of its own takes the text inside it as its name.
        for (lint.frame.commands) |*item| {
            const line = lint.text_of(item) orelse continue;
            var at = line.start;
            for (0..DEPTH_MAX) |_| {
                const declared = ctx.ids.get(at) orelse break;
                if (lint.controls.getPtr(at)) |control| {
                    if (control.name.len == 0) control.name = line.text;
                }
                at = declared.parent;
            }
        }
    }

    fn add_control(lint: *Lint, id: Id, role: Role, name: []const u8) Allocator.Error!void {
        const declared = lint.ctx.ids.get(id) orelse return;
        const rect = lint.ctx.box_of(id) orelse return;
        if (lint.is_inert(id)) return;
        const slot = try lint.controls.getOrPut(lint.arena, id);
        if (slot.found_existing) {
            if (slot.value_ptr.name.len == 0) slot.value_ptr.name = name;
            return;
        }
        const clip = lint.clip_of(declared.clip_parent, rect);
        slot.value_ptr.* = .{
            .id = id,
            .role = role,
            .tag = lint.ctx.tag_of(id) orelse "",
            .name = name,
            .rect = rect,
            .shown = clip.shown,
            .outside = clip.side > lint.tolerance() or clip.height > lint.tolerance(),
        };
    }

    fn check_control(lint: *Lint, control: *const Control) Allocator.Error!void {
        if (control.outside) try lint.add(.outside, control, null);
        if (control.name.len == 0) try lint.add(.unnamed, control, null);
        if (lint.ctx.metrics.unit == .cell) return;
        // A Tab stop with no control role (a pane that scrolls) is not a pointer target.
        if (!is_control(control.role)) return;
        const side = @min(control.rect.width, control.rect.height);
        if (side < HIT_SIDE_MIN - 0.01) try lint.add(.small_target, control, null);
    }

    fn check_overlaps(lint: *Lint) Allocator.Error!void {
        const controls = lint.controls.values();
        const slack = lint.tolerance();
        for (controls, 0..) |*first, index| {
            if (!is_control(first.role)) continue;
            const a = first.shown orelse continue;
            const layer = lint.ctx.ids.get(first.id).?.layer;
            for (controls[index + 1 ..]) |*second| {
                if (!is_control(second.role)) continue;
                const b = second.shown orelse continue;
                const width = @min(a.x + a.width, b.x + b.width) - @max(a.x, b.x);
                const height = @min(a.y + a.height, b.y + b.height) - @max(a.y, b.y);
                if (width <= slack or height <= slack) continue;
                if (lint.ctx.ids.get(second.id).?.layer != layer) continue;
                // An action drawn after its row and inside it takes its own click.
                if (holds(a, b, slack) and !holds(b, a, slack)) continue;
                if (lint.is_inside(second.id, first.id)) continue;
                if (lint.is_inside(first.id, second.id)) continue;
                try lint.add(.overlap, first, second);
            }
        }
    }

    fn check_texts(lint: *Lint) Allocator.Error!u32 {
        var total: u32 = 0;
        for (lint.frame.commands) |*item| {
            const line = lint.text_of(item) orelse continue;
            if (lint.is_inert(line.start)) continue;
            total += 1;
            const owner = lint.owner_of(line.start);
            if (owner) |control| {
                // The caret moves the text of a field, and one report covers a lost control.
                if (control.role == .text_field or control.outside) continue;
            }
            var rect = item.box;
            if (lint.options.measure) |measure| {
                const data = lint.frame.user_data(item).?;
                const kind: ymui.metrics.LabelType = .{
                    .role = data.role,
                    .style = data.type_style,
                };
                // A wrapped line keeps the space at its break, which draws no ink.
                const inked = std.mem.trimEnd(u8, line.raw, " \n");
                rect.width = @max(rect.width, measure.label(kind, inked).width);
            }
            const clip = lint.clip_of(line.start, rect);
            const rule: Rule = if (clip.height > rect.height * LINE_CUT_MAX)
                .outside
            else if (clip.side > lint.tolerance())
                if (clip.shown == null) .outside else .cut_text
            else
                continue;
            try lint.add(rule, &.{
                .id = line.start,
                .role = .text,
                .tag = lint.ctx.tag_of(line.start) orelse "",
                .name = line.text,
                .rect = rect,
                .shown = clip.shown,
                .outside = true,
            }, null);
        }
        return total;
    }

    const Line = struct { start: Id, raw: []const u8, text: []const u8 };

    /// The drawn words of a text command and its element; null: an icon, no ink, or a text of a
    /// canvas (it names no element, so its clip is not known).
    fn text_of(lint: *const Lint, item: *const ymui.command.Command) ?Line {
        const payload = switch (item.kind) {
            .text => |payload| payload,
            else => return null,
        };
        const data = lint.frame.user_data(item) orelse return null;
        if (data.icon != .none or data.file_icon != null or payload.color.a == 0) return null;
        const raw = lint.frame.bytes(payload.text);
        const text = std.mem.trim(u8, raw, " \n");
        if (text.len == 0) return null;
        const start = if (lint.ctx.ids.contains(data.id)) data.id else data.parent;
        if (!lint.ctx.ids.contains(start)) return null;
        return .{ .start = start, .raw = raw, .text = text };
    }

    const Clip = struct {
        shown: ?Rect,
        /// The width and the height that no scroll brings back.
        side: f32 = 0,
        height: f32 = 0,
        /// The directions in which a scroll moves the item. It also brings back what a clip
        /// around that scroll cuts.
        reach: ymui.Context.ScrollEntry = .{ .id = .none, .wheel_id = .none },
    };

    /// Cuts `rect` with each clip from `start` up, then with the window.
    fn clip_of(lint: *const Lint, start: Id, rect: Rect) Clip {
        var clip: Clip = .{ .shown = rect };
        var at = start;
        for (0..DEPTH_MAX) |_| {
            const declared = lint.ctx.ids.get(at) orelse break;
            if (declared.clip_x or declared.clip_y) {
                if (lint.ctx.box_of(at)) |box| {
                    lint.cut(&clip, box, declared.clip_x, declared.clip_y, at);
                }
            }
            at = declared.clip_parent;
        }
        const size = lint.ctx.metrics.size;
        const window: Rect = .{ .width = size.width, .height = size.height };
        lint.cut(&clip, window, true, true, .none);
        return clip;
    }

    fn cut(lint: *const Lint, clip: *Clip, box: Rect, x: bool, y: bool, owner: Id) void {
        const shown = clip.shown orelse return;
        const reach = &clip.reach;
        for (lint.ctx.scroll_entries[0..lint.ctx.scroll_entry_count]) |entry| {
            if (owner == .none or entry.id != owner) continue;
            reach.can_left = reach.can_left or entry.can_left;
            reach.can_right = reach.can_right or entry.can_right;
            reach.can_up = reach.can_up or entry.can_up;
            reach.can_down = reach.can_down or entry.can_down;
        }
        var left = shown.x;
        var right = shown.x + shown.width;
        var top = shown.y;
        var bottom = shown.y + shown.height;
        if (x) {
            left = std.math.clamp(box.x, left, right);
            right = std.math.clamp(box.x + box.width, left, right);
            const lost_left = left - shown.x;
            const lost_right = shown.x + shown.width - right;
            if (!reach.can_left) clip.side = @max(clip.side, lost_left);
            if (!reach.can_right) clip.side = @max(clip.side, lost_right);
        }
        if (y) {
            top = std.math.clamp(box.y, top, bottom);
            bottom = std.math.clamp(box.y + box.height, top, bottom);
            const lost_top = top - shown.y;
            const lost_bottom = shown.y + shown.height - bottom;
            if (!reach.can_up) clip.height = @max(clip.height, lost_top);
            if (!reach.can_down) clip.height = @max(clip.height, lost_bottom);
        }
        clip.shown = if (right > left and bottom > top)
            .{ .x = left, .y = top, .width = right - left, .height = bottom - top }
        else
            null;
    }

    fn owner_of(lint: *const Lint, start: Id) ?*const Control {
        var at = start;
        for (0..DEPTH_MAX) |_| {
            if (lint.controls.getPtr(at)) |control| return control;
            at = (lint.ctx.ids.get(at) orelse return null).parent;
        }
        return null;
    }

    /// By declaration or by layout: a popup's content can differ in the two.
    fn is_inside(lint: *const Lint, id: Id, ancestor: Id) bool {
        var by_id = id;
        var by_layout = id;
        for (0..DEPTH_MAX) |_| {
            by_id = if (lint.ctx.ids.get(by_id)) |declared| declared.parent else .none;
            by_layout = if (lint.ctx.ids.get(by_layout)) |declared|
                declared.clip_parent
            else
                .none;
            if (by_id == ancestor or by_layout == ancestor) return true;
            if (by_id == .none and by_layout == .none) return false;
        }
        return false;
    }

    fn tolerance(lint: *const Lint) f32 {
        return switch (lint.ctx.metrics.unit) {
            .cell => 0.5,
            .pixel => 1,
        };
    }

    fn add(
        lint: *Lint,
        rule: Rule,
        control: *const Control,
        other: ?*const Control,
    ) Allocator.Error!void {
        const declared = lint.ctx.ids.get(control.id);
        const fault: Fault = .{
            .rule = rule,
            .role = control.role,
            .tag = control.tag,
            .name = control.name,
            .rect = control.rect,
            .other = if (other) |item|
                .{ .tag = item.tag, .name = item.name, .rect = item.rect }
            else
                null,
            .shown = control.shown,
            .file = if (declared) |item| item.source.file else "",
            .line = if (declared) |item| item.source.line else 0,
        };
        for (lint.options.allow) |allow| if (allow.takes(fault)) {
            lint.allowed += 1;
            return;
        };
        try lint.faults.append(lint.arena, fault);
    }
};

fn holds(outer: Rect, inner: Rect, tolerance: f32) bool {
    return inner.x >= outer.x - tolerance and inner.y >= outer.y - tolerance and
        inner.x + inner.width <= outer.x + outer.width + tolerance and
        inner.y + inner.height <= outer.y + outer.height + tolerance;
}

const testing = std.testing;
const element = ymui.element;
const Error = ymui.context.Error;
const TestHarness = @import("harness.zig").TestHarness;

/// One frame per rule: `bad` breaks it, else the same frame is right.
const RuleScreen = struct {
    rule: Rule,
    bad: bool,
    /// The clip of `outside` and `cut_text` scrolls to its end.
    scrolls: bool = false,

    pub fn run(screen: *RuleScreen, ctx: *Context) Error!void {
        _ = try ymui.component.column_begin(ctx, @src(), .{ .tag = "column", .gap = .md });
        defer ymui.component.column_end(ctx);
        switch (screen.rule) {
            .outside => {
                // The pane around the clip cuts more than the clip.
                _ = try element.box_begin(ctx, @src(), .{
                    .height = .{ .fixed = 36 },
                    .clip_y = true,
                });
                defer element.box_end(ctx);
                const clip = try element.box_begin(ctx, @src(), .{
                    .width = .{ .fixed = 200 },
                    .height = .{ .fixed = 40 },
                    .clip_x = true,
                    .clip_y = true,
                });
                defer element.box_end(ctx);
                if (screen.scrolls) ctx.record_scroll(.{
                    .id = clip,
                    .wheel_id = clip,
                    .can_down = true,
                });
                try button(ctx, @src(), "save", "Save", 100, if (screen.bad) 80 else 30);
            },
            .cut_text => {
                const clip = try element.box_begin(ctx, @src(), .{
                    .width = .{ .fixed = if (screen.bad) 40 else 400 },
                    .clip_x = true,
                });
                defer element.box_end(ctx);
                if (screen.scrolls) ctx.record_scroll(.{
                    .id = clip,
                    .wheel_id = clip,
                    .can_right = true,
                });
                _ = try element.label(ctx, @src(), "A title with many words", .{
                    .tag = "title",
                    .wrap = .none,
                });
            },
            .overlap => {
                _ = try element.box_begin(ctx, @src(), .{});
                defer element.box_end(ctx);
                {
                    const width: f32 = if (screen.bad) 60 else 100;
                    _ = try element.box_begin(ctx, @src(), .{ .width = .{ .fixed = width } });
                    defer element.box_end(ctx);
                    try button(ctx, @src(), "first", "First", 100, 30);
                }
                try button(ctx, @src(), "second", "Second", 100, 30);
            },
            .unnamed => try button(
                ctx,
                @src(),
                "close",
                if (screen.bad) "" else "Close",
                30,
                30,
            ),
            .small_target => try button(ctx, @src(), "x", "X", if (screen.bad) 16 else 24, 24),
        }
    }

    fn button(
        ctx: *Context,
        src: std.lang.SourceLocation,
        tag: []const u8,
        name: []const u8,
        width: f32,
        height: f32,
    ) Error!void {
        const id = try ctx.make_id(src, .none);
        _ = try element.interact(ctx, src, id, .{});
        try element.box_open(ctx, id, .{
            .tag = tag,
            .semantic = .button,
            .accessible_label = name,
            .width = .{ .fixed = width },
            .height = .{ .fixed = height },
        });
        ctx.close();
    }
};

test "lint: each rule finds its bad frame, and only that fault, and passes the good one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (std.enums.values(Rule)) |rule| {
        for ([_]bool{ true, false }) |bad| {
            var h: TestHarness(RuleScreen) = try .init(testing.allocator, .{});
            defer h.deinit();
            var screen: RuleScreen = .{ .rule = rule, .bad = bad };
            _ = try h.settle(&screen);
            const report = try h.lint_frame(&screen, arena.allocator(), &.{});
            errdefer for (report.faults) |fault| std.debug.print("{t}: {f}\n", .{ rule, fault });
            try testing.expect(report.controls + report.texts > 0);
            try testing.expectEqual(@intFromBool(bad), report.faults.len);
            try testing.expectEqual(@intFromBool(bad), report.count(rule));
        }
    }
}

test "lint: a scroll that reaches the hidden part is not a fault" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]Rule{ .outside, .cut_text }) |rule| {
        var h: TestHarness(RuleScreen) = try .init(testing.allocator, .{});
        defer h.deinit();
        var screen: RuleScreen = .{ .rule = rule, .bad = true, .scrolls = true };
        _ = try h.settle(&screen);
        const report = try h.lint_frame(&screen, arena.allocator(), &.{});
        try testing.expectEqual(0, report.faults.len);
    }
}

test "lint: the report names the control, its box and the rule; an allow entry takes it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var h: TestHarness(RuleScreen) = try .init(testing.allocator, .{});
    defer h.deinit();
    var screen: RuleScreen = .{ .rule = .small_target, .bad = true };
    _ = try h.settle(&screen);
    const report = try h.lint_frame(&screen, arena.allocator(), &.{});
    const text = try arena.allocator().print("{f}", .{report.faults[0]});
    try testing.expect(std.mem.startsWith(u8, text, "small_target button tag=x \"X\" at "));
    try testing.expect(std.mem.find(u8, text, " 16x24 (lint.zig:") != null);

    const other_rule = [_]Allow{.{ .rule = .overlap, .label = "x", .reason = "test" }};
    const kept = try h.lint_frame(&screen, arena.allocator(), &other_rule);
    try testing.expectEqual(1, kept.faults.len);
    const same = [_]Allow{.{ .rule = .small_target, .label = "x", .reason = "test" }};
    const taken = try h.lint_frame(&screen, arena.allocator(), &same);
    try testing.expectEqual(0, taken.faults.len);
    try testing.expectEqual(1, taken.allowed);
}

/// A small button on the page and one in the modal layer over it.
const ModalScreen = struct {
    open: bool,

    pub fn run(screen: *ModalScreen, ctx: *Context) Error!void {
        try RuleScreen.button(ctx, @src(), "page", "Page", 16, 24);
        if (!screen.open) return;
        const id = try element.box_begin(ctx, @src(), .{});
        try ctx.layer_push(.modal, id, 1, true, .block);
        defer ctx.layer_pop();
        try RuleScreen.button(ctx, @src(), "modal", "Modal", 16, 24);
    }
};

test "lint: an open modal hides the faults of the page below it, not its own" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }, [_][]const u8{ "page", "modal" }) |open, tag| {
        var h: TestHarness(ModalScreen) = try .init(testing.allocator, .{});
        defer h.deinit();
        var screen: ModalScreen = .{ .open = open };
        _ = try h.settle(&screen);
        const report = try h.lint_frame(&screen, arena.allocator(), &.{});
        try testing.expectEqual(1, report.faults.len);
        try testing.expectEqualStrings(tag, report.faults[0].tag);
    }
}

/// A row of a fixed width: it fits the wide windows and not the narrow one.
const WideScreen = struct {
    pub fn run(_: *WideScreen, ctx: *Context) Error!void {
        try RuleScreen.button(ctx, @src(), "wide", "Wide", 1000, 30);
    }
};

test "lint: a size sweep finds the fault at the narrow size and sets the size back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var h: TestHarness(WideScreen) = try .init(testing.allocator, .{});
    defer h.deinit();
    var screen: WideScreen = .{};
    _ = try h.settle(&screen);
    const before = h.sim.testing.frame_metrics.size;
    const reports = try h.lint_sizes(&screen, arena.allocator(), &.{});
    try testing.expectEqual(1, reports[0].count(.outside));
    try testing.expectEqual(0, reports[1].faults.len);
    try testing.expectEqual(0, reports[2].faults.len);
    try testing.expectEqual(before, h.sim.testing.frame_metrics.size);
}
