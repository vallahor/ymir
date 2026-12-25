//! Reusable Agent & Workflow Icon Picker shared by Settings (Subagents) and Workflows Studio.
//! Uses calm Targino semantic tokens via `titan.themes.tokens_of(&ctx.options.theme)`.
const std = @import("std");
const titan = @import("titan");

const elements = titan.elements;
const div = elements.div;
const Context = titan.Context;
const Error = titan.context.Error;
const Icon = titan.command.Icon;
const Key = titan.id.Key;
const Source = std.lang.SourceLocation;

pub const Choice = union(enum) {
    inherit,
    none,
    icon: Icon,

    pub fn id(choice: Choice) []const u8 {
        return switch (choice) {
            .inherit => "inherit",
            .none => "none",
            .icon => |ic| for (ENTRIES) |entry| {
                if (entry.icon == ic) break entry.id;
            } else @tagName(ic),
        };
    }

    pub fn label(choice: Choice, inherit_label: []const u8) []const u8 {
        return switch (choice) {
            .inherit => inherit_label,
            .none => "No icon",
            .icon => |ic| for (ENTRIES) |entry| {
                if (entry.icon == ic) break entry.label;
            } else @tagName(ic),
        };
    }

    const Special = enum { inherit, none };

    pub fn parse(raw: []const u8) Choice {
        if (raw.len == 0) return .inherit;
        if (std.meta.stringToEnum(Special, raw)) |special| {
            return switch (special) {
                .inherit => .inherit,
                .none => .none,
            };
        }
        for (ENTRIES) |entry| {
            if (std.mem.eql(u8, entry.id, raw)) return .{ .icon = entry.icon };
        }
        return .inherit;
    }

    pub fn eql(a: Choice, b: Choice) bool {
        return std.meta.eql(a, b);
    }
};

pub const Entry = struct {
    icon: Icon,
    id: []const u8,
    label: []const u8,
};

pub const ENTRIES = [_]Entry{
    .{ .icon = .bot, .id = "bot", .label = "Agent" },
    .{ .icon = .brain, .id = "brain", .label = "Reason" },
    .{ .icon = .sparkles, .id = "sparkles", .label = "Spark" },
    .{ .icon = .zap, .id = "zap", .label = "Fast" },
    .{ .icon = .shield, .id = "shield", .label = "Guard" },
    .{ .icon = .bug, .id = "bug", .label = "Debug" },
    .{ .icon = .hammer, .id = "hammer", .label = "Build" },
    .{ .icon = .flask_conical, .id = "flask", .label = "Test" },
    .{ .icon = .cpu, .id = "cpu", .label = "Compute" },
    .{ .icon = .layers, .id = "layers", .label = "Stack" },
    .{ .icon = .terminal, .id = "terminal", .label = "Shell" },
    .{ .icon = .git_branch, .id = "branch", .label = "Branch" },
    .{ .icon = .git_pull_request, .id = "pr", .label = "Review" },
    .{ .icon = .globe, .id = "globe", .label = "Web" },
    .{ .icon = .lock, .id = "lock", .label = "Gate" },
    .{ .icon = .eye, .id = "eye", .label = "Inspect" },
    .{ .icon = .circle_check, .id = "check", .label = "Check" },
    .{ .icon = .triangle, .id = "oracle", .label = "Oracle" },
    .{ .icon = .diamond, .id = "diamond", .label = "Core" },
    .{ .icon = .list_todo, .id = "plan", .label = "Plan" },
};

pub const State = struct {
    open: bool = false,
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "icon_picker",
    allow_inherit: bool = true,
    inherit_label: []const u8 = "Inherit default",
    title: []const u8 = "Choose icon",
    compact: bool = false,
};

const TAG_BYTES_MAX = 64;
const COLS_WIDE: usize = 5;
const COLS_COMPACT: usize = 4;

fn subtag(buf: *[TAG_BYTES_MAX]u8, prefix: []const u8, suffix: []const u8) []const u8 {
    return std.mem.print(buf, "{s}_{s}", .{ prefix, suffix }) catch prefix;
}

/// Draws the trigger pill, optional Remove action, and expandable icon grid tray.
/// Returns `true` when `choice` changes.
pub fn draw(
    ctx: *Context,
    comptime src: Source,
    choice: *Choice,
    state: *State,
    options: Options,
) Error!bool {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const scale = if (ctx.metrics.unit == .pixel) ctx.metrics.line / 20 else 1;
    var changed = false;

    const wrap_id = try ctx.make_id(src, options.key);
    var wrap_tree = elements.open(ctx);
    const wrap = try wrap_tree.begin_free(ctx, div().with_id(wrap_id)
        .tag(options.tag).flex_col().w(.grow).gap(.xs));
    defer wrap.end(ctx);

    {
        var bar_tree = elements.open(ctx);
        const bar = try bar_tree.begin_free(
            ctx,
            div().at(@src()).flex_row().items_center().gap(.xs),
        );
        defer bar.end(ctx);

        var trig_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
        const trig_tag = subtag(&trig_tag_buf, options.tag, "trigger");
        const trig_h = ctx.metrics.px(if (options.compact) 26 else 28, 1);
        const is_none = choice.* == .none;
        const cur_label = switch (choice.*) {
            .inherit => if (options.allow_inherit) options.inherit_label else "Default",
            .none, .icon => choice.label(options.inherit_label),
        };
        const trigger_id = try ctx.make_id(@src(), options.key);
        const trigger_hit = try titan.element.interact(ctx, @src(), trigger_id, .{});
        const trig_bg = if (state.open)
            tokens.selection
        else if (trigger_hit.hovered)
            tokens.hover
        else
            tokens.input;
        const trig_border = if (state.open)
            tokens.accent
        else if (trigger_hit.hovered)
            tokens.border_focus
        else
            tokens.border;

        {
            var trig_tree = elements.open(ctx);
            const trig = try trig_tree.begin_free(ctx, div().at(@src()).with_id(trigger_id)
                .hit(trigger_hit).tag(trig_tag).semantic(.button).accessible_label(options.title)
                .flex_row().items_center().gap(.xs).h(.{ .fixed = trig_h }).px(.sm)
                .rounded(.field).border_1().fill_override(trig_bg).border_rgba(trig_border));
            defer trig.end(ctx);

            const pv_size = ctx.metrics.px(18, 1);
            {
                var pv_tree = elements.open(ctx);
                const pv = try pv_tree.begin_free(ctx, div().at(@src())
                    .w(.{ .fixed = pv_size }).h(.{ .fixed = pv_size })
                    .justify_center().items_center().rounded(.inner).border_1()
                    .fill_override(tokens.surface_2).border_rgba(tokens.border_soft));
                defer pv.end(ctx);
                switch (choice.*) {
                    .none => {
                        _ = try titan.label(ctx, @src(), "∅", .{
                            .role = .small,
                            .ink_override = tokens.faint,
                            .wrap = .none,
                        });
                    },
                    .inherit => {
                        const fallback_icon: Icon = if (options.allow_inherit)
                            .rotate_ccw
                        else
                            .sparkles;
                        _ = try titan.label(ctx, @src(), fallback_icon.glyph(), .{
                            .icon = fallback_icon,
                            .icon_size = .small,
                            .ink_override = tokens.muted,
                            .wrap = .none,
                        });
                    },
                    .icon => |ic| {
                        _ = try titan.label(ctx, @src(), ic.glyph(), .{
                            .icon = ic,
                            .icon_size = .small,
                            .ink_override = tokens.accent,
                            .wrap = .none,
                        });
                    },
                }
            }

            _ = try titan.label(ctx, @src(), cur_label, .{
                .role = .small,
                .ink_override = tokens.strong,
                .wrap = .none,
            });

            const chev: Icon = if (state.open) .chevron_up else .chevron_down;
            _ = try titan.label(ctx, @src(), chev.glyph(), .{
                .icon = chev,
                .icon_size = .small,
                .ink_override = tokens.faint,
                .wrap = .none,
            });
        }
        if (trigger_hit.fired()) {
            state.open = !state.open;
            ctx.refresh(@src());
        }

        if (!is_none) {
            var rm_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
            if (try titan.Button.draw(ctx, @src(), "Remove", .{
                .key = options.key,
                .tag = subtag(&rm_tag_buf, options.tag, "remove"),
                .variant = .subtle,
                .size = .compact,
                .role = .small,
            })) {
                choice.* = .none;
                state.open = false;
                changed = true;
                ctx.refresh(@src());
            }
        }
    }

    if (state.open) {
        var tray_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
        var tray_tree = elements.open(ctx);
        const tray = try tray_tree.begin_free(ctx, div().at(@src())
            .tag(subtag(&tray_tag_buf, options.tag, "tray"))
            .flex_col().w(.grow).p(.sm).gap(.xs).rounded(.card).border_1()
            .fill_override(tokens.surface_2).border_rgba(tokens.border_focus));
        defer tray.end(ctx);

        {
            var hdr_tree = elements.open(ctx);
            const hdr = try hdr_tree.begin_free(ctx, div().at(@src())
                .flex_row().w(.grow).items_center().gap(.xs));
            defer hdr.end(ctx);

            _ = try titan.label(ctx, @src(), options.title, .{
                .role = .small,
                .ink_override = tokens.strong,
                .wrap = .none,
            });
            try titan.spacer(ctx, @src(), .none);

            if (options.allow_inherit) {
                var inh_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
                if (try titan.Button.draw(ctx, @src(), "Inherit", .{
                    .key = options.key,
                    .tag = subtag(&inh_tag_buf, options.tag, "inherit"),
                    .variant = .subtle,
                    .size = .compact,
                    .role = .small,
                    .on = choice.* == .inherit,
                })) {
                    choice.* = .inherit;
                    state.open = false;
                    changed = true;
                    ctx.refresh(@src());
                }
            }
            var none_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
            if (try titan.Button.draw(ctx, @src(), "No icon", .{
                .key = options.key,
                .tag = subtag(&none_tag_buf, options.tag, "none"),
                .variant = .subtle,
                .size = .compact,
                .role = .small,
                .on = choice.* == .none,
            })) {
                choice.* = .none;
                state.open = false;
                changed = true;
                ctx.refresh(@src());
            }
        }

        const cols = if (options.compact) COLS_COMPACT else COLS_WIDE;
        const cell_h = @max(ctx.metrics.px(28, 1), 24 * scale);
        var idx: usize = 0;
        while (idx < ENTRIES.len) : (idx += cols) {
            const end = @min(idx + cols, ENTRIES.len);
            var row_tree = elements.open(ctx);
            const row = try row_tree.begin_free(ctx, div().at(@src()).key(idx)
                .flex_row().w(.grow).gap(.xs));
            defer row.end(ctx);

            for (ENTRIES[idx..end], idx..) |entry, pos| {
                const active = switch (choice.*) {
                    .icon => |ic| ic == entry.icon,
                    else => false,
                };
                var item_tag_buf: [TAG_BYTES_MAX]u8 = undefined;
                const item_tag = subtag(&item_tag_buf, options.tag, entry.id);
                const cell_id = try ctx.make_id(@src(), .{ .number = pos });
                const cell_hit = try titan.element.interact(ctx, @src(), cell_id, .{});
                const cell_bg = if (active)
                    tokens.selection
                else if (cell_hit.hovered)
                    tokens.hover
                else
                    tokens.canvas;
                const cell_border = if (active)
                    tokens.accent
                else if (cell_hit.hovered)
                    tokens.border_focus
                else
                    tokens.border_soft;

                {
                    var cell_tree = elements.open(ctx);
                    const cell = try cell_tree.begin_free(ctx, div().at(@src()).with_id(cell_id)
                        .hit(cell_hit).tag(item_tag).semantic(.button).accessible_label(entry.label)
                        .flex_row().w(.grow).h(.{ .fixed = cell_h }).px(.xs).gap(.xs)
                        .items_center().rounded(.inner).border_1()
                        .fill_override(cell_bg).border_rgba(cell_border));
                    defer cell.end(ctx);

                    _ = try titan.label(ctx, @src(), entry.icon.glyph(), .{
                        .icon = entry.icon,
                        .icon_size = .small,
                        .ink_override = if (active) tokens.accent else tokens.muted,
                        .wrap = .none,
                    });
                    _ = try titan.label(ctx, @src(), entry.label, .{
                        .role = .small,
                        .ink_override = if (active) tokens.strong else tokens.text,
                        .wrap = .none,
                    });
                }
                if (cell_hit.fired()) {
                    choice.* = .{ .icon = entry.icon };
                    state.open = false;
                    changed = true;
                    ctx.refresh(@src());
                }
            }
        }
    }

    return changed;
}

test "icon_picker: parse and id roundtrip across entries" {
    const testing = std.testing;
    try testing.expect(Choice.parse("inherit").eql(.inherit));
    try testing.expect(Choice.parse("").eql(.inherit));
    try testing.expect(Choice.parse("none").eql(.none));
    for (ENTRIES) |entry| {
        const parsed = Choice.parse(entry.id);
        try testing.expectEqual(entry.icon, parsed.icon);
        try testing.expectEqualStrings(entry.id, parsed.id());
        try testing.expectEqualStrings(entry.label, parsed.label("Inherit"));
    }
}

test "icon_picker: clicking trigger opens tray and picks or removes an icon" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer screen.deinit();

    const Probe = struct {
        choice: Choice = .inherit,
        state: State = .{},
        changes: u32 = 0,
        pub fn run(p: *@This(), c: *Context) Error!void {
            if (try draw(c, @src(), &p.choice, &p.state, .{ .tag = "test_ip" })) {
                p.changes += 1;
            }
        }
    };
    var probe: Probe = .{};
    _ = try screen.settle(ctx, &probe);
    try testing.expect(!probe.state.open);

    const trig = ctx.box_of(ctx.find_tag("test_ip_trigger").?).?;
    try screen.click(trig.center());
    _ = try screen.settle(ctx, &probe);
    try testing.expect(probe.state.open);

    const spark = ctx.box_of(ctx.find_tag("test_ip_sparkles").?).?;
    try screen.click(spark.center());
    _ = try screen.settle(ctx, &probe);
    try testing.expect(!probe.state.open);
    try testing.expect(probe.choice.eql(.{ .icon = .sparkles }));
    try testing.expectEqual(@as(u32, 1), probe.changes);

    const rm = ctx.box_of(ctx.find_tag("test_ip_remove").?).?;
    try screen.click(rm.center());
    _ = try screen.settle(ctx, &probe);
    try testing.expect(probe.choice.eql(.none));
    try testing.expectEqual(@as(u32, 2), probe.changes);
}

test "icon_picker: allow_inherit=false with .inherit is safe and sibling keys stay distinct" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer screen.deinit();

    const Probe = struct {
        a: Choice = .inherit,
        b: Choice = .inherit,
        sa: State = .{},
        sb: State = .{},
        fn draw_one(
            c: *Context,
            ch: *Choice,
            st: *State,
            key_num: u64,
            tag: []const u8,
        ) Error!void {
            _ = try draw(c, @src(), ch, st, .{
                .key = .{ .number = key_num },
                .tag = tag,
                .allow_inherit = false,
            });
        }
        pub fn run(p: *@This(), c: *Context) Error!void {
            var root = elements.open(c);
            const col = try root.begin_free(c, div().at(@src()).flex_col().w(.grow).gap(.sm));
            defer col.end(c);
            try draw_one(c, &p.a, &p.sa, 1, "ip_a");
            try draw_one(c, &p.b, &p.sb, 2, "ip_b");
        }
    };
    var probe: Probe = .{};
    _ = try screen.settle(ctx, &probe);

    const id_a = ctx.find_tag("ip_a_trigger").?;
    const id_b = ctx.find_tag("ip_b_trigger").?;
    try testing.expect(id_a != id_b);

    try screen.click(ctx.box_of(id_b).?.center());
    _ = try screen.settle(ctx, &probe);
    try testing.expect(!probe.sa.open);
    try testing.expect(probe.sb.open);

    const bot_b = ctx.box_of(ctx.find_tag("ip_b_bot").?).?;
    try screen.click(bot_b.center());
    _ = try screen.settle(ctx, &probe);
    try testing.expect(probe.a.eql(.inherit));
    try testing.expect(probe.b.eql(.{ .icon = .bot }));
}
