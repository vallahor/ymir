//! The account view in the graphical status row.
const std = @import("std");
const titan = @import("titan");
const ProviderUsage = @import("ymir_client").ProviderUsage;
const Context = titan.Context;
const elements = titan.elements;
const div = elements.div;
const Gap = titan.components.Gap;
pub const Error = titan.Canvas.Error;
const CARD_LAYER = .menu;
const CARD_FILL: titan.command.ColorToken = .surface;
const SMALL: titan.element.LabelOptions = .{ .role = .small, .color = .muted, .wrap = .none };
const FAINT: titan.element.LabelOptions = .{ .role = .small, .color = .faint_text, .wrap = .none };
const Row = @import("ymir_client").provider_usage.Row;

pub const Popover = struct {
    pinned: bool = false,
    suppress_hover: bool = false,
    card: titan.Id = .none,

    pub fn dismiss(view: *Popover, usage: *ProviderUsage) void {
        view.* = .{ .suppress_hover = true };
        usage.shown = false;
    }

    pub fn keys(view: *Popover, usage: *ProviderUsage, ctx: *Context) void {
        if (!usage.shown) return;
        for (ctx.frame_events()) |*event| {
            if (event.handled or event.data != .key) continue;
            const key = event.data.key;
            if (key.action != .press or key.code != .escape) continue;
            ctx.handle(event, @src());
            view.dismiss(usage);
            ctx.refresh(@src());
            return;
        }
    }
};

/// Draws when windows exist, a usage read reported a failure, or the ChatGPT link applies.
fn visible(usage: *const ProviderUsage) bool {
    if (!usage.available()) return false;
    if (usage.website() != null) return true;
    if (usage.failure_label() != null) return true;
    const snapshot = usage.snapshot orelse return false;
    return snapshot.count != 0;
}

pub fn width_of(usage: *const ProviderUsage, ctx: *Context) f32 {
    if (!visible(usage)) return 0;
    const gap: f32 = @floatFromInt(ctx.metrics.space(.row_gap));
    if (usage.website() != null) {
        return ctx.text_size(.small, ProviderUsage.WEBSITE_LABEL).width + gap;
    }
    if (usage.failure_label()) |label| {
        return ctx.text_size(.small, label).width + gap;
    }
    var width: f32 = 0;
    if (usage.snapshot) |*snapshot| {
        const rows = snapshot.rows();
        const selection = usage.compact_selection();
        for (selection.items(), 0..) |entry, index| {
            const row = &rows[entry.row_index];
            var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
            const line = usage.compact_labeled(row, entry.label_override, &buffer);
            if (index > 0) width += gap + ctx.text_size(.small, "·").width + gap;
            if (line.meter != null) {
                width += ctx.text_size(.small, line.label).width + meter_width(ctx) + 2 * gap;
            }
            width += ctx.text_size(.small, line.value).width;
        }
    }
    return width;
}

pub fn draw(
    view: *Popover,
    usage: *ProviderUsage,
    ctx: *Context,
    interactive: bool,
    width_max: f32,
    row: titan.Id,
) Error!void {
    if (!usage.shown and view.card != .none) view.dismiss(usage);
    if (!visible(usage)) return;
    const pixels = ctx.metrics.unit == .pixel;
    if (!pixels) {
        try compact_rows(usage, ctx, false);
        return;
    }
    const id = try ctx.make_id(@src(), .none);
    const hit = try titan.element.interact(ctx, @src(), id, .{ .disabled = !interactive });
    const hovering_card = hovering: {
        var card = ctx.target_of(view.card) orelse break :hovering false;
        if (usage.website() == null) break :hovering ctx.hovered(card);
        // Keep the card under the pointer while its link captures a press. Route in
        // the card's layer so its own occluder does not close the card before the click.
        card.layer = CARD_LAYER;
        break :hovering ctx.pointer_match(card) == .yes;
    };
    const hovering = ctx.support_hover and (hit.hovered or hovering_card);
    if (!hovering) view.suppress_hover = false;
    if (hit.fired()) {
        view.pinned = !view.pinned;
        view.suppress_hover = !view.pinned;
    }
    if (!interactive) view.dismiss(usage);
    const open = interactive and (view.pinned or (hovering and !view.suppress_hover));
    if (open != usage.shown) ctx.refresh(@src());
    usage.shown = open;
    try titan.element.box_open(ctx, id, .{
        .tag = "provider_usage",
        .semantic = .button,
        .accessible_label = "Provider usage",
        .states = hit.states(open, false),
        .direction = .row,
        .height = .{ .fixed = ctx.metrics.line },
        .align_y = .center,
        .gap = .row_gap,
        .fill = if (hit.ring) .hover else .none,
    });
    defer titan.box_end(ctx);
    if (width_of(usage, ctx) <= width_max) {
        try compact_rows(usage, ctx, true);
    } else {
        _ = try titan.label(ctx, @src(), "Usage", SMALL);
    }
    const chip = ctx.box_of(id);
    const area = ctx.box_of(row) orelse chip;
    view.card = if (open and chip != null)
        try draw_usage_popup(usage, ctx, chip.?, area.?)
    else
        .none;
    if (open and chip == null) ctx.refresh(@src());
}

fn compact_rows(usage: *const ProviderUsage, ctx: *Context, pixels: bool) Error!void {
    if (usage.website() != null) {
        _ = try titan.label(ctx, @src(), ProviderUsage.WEBSITE_LABEL, SMALL);
        return;
    }
    if (usage.failure_label()) |label| {
        _ = try titan.label(ctx, @src(), label, FAINT);
        return;
    }
    if (usage.snapshot) |*snapshot| {
        const rows = snapshot.rows();
        const selection = usage.compact_selection();
        if (selection.count > 0) {
            for (selection.items(), 0..) |entry, index| {
                const row = &rows[entry.row_index];
                var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
                const line = usage.compact_labeled(row, entry.label_override, &buffer);
                var label = SMALL;
                label.key = .{ .number = index };
                const fresh = pixels and snapshot.state == .fresh;
                label.color = if (fresh) .faint_text else .muted;
                if (index > 0) _ = try titan.label(ctx, @src(), "·", label);
                var value = label;
                if (line.meter) |meter| {
                    _ = try titan.label(ctx, @src(), line.label, label);
                    try draw_meter(ctx, index, meter, snapshot.state == .stale);
                    if (fresh) value.color = tone_color(meter.tone, .muted);
                }
                _ = try titan.label(ctx, @src(), line.value, value);
            }
            return;
        }
    }
}

/// Dim under 70 %, warning under 90 %, danger above; `quiet` is the color under 70 %.
fn tone_color(tone: ProviderUsage.Tone, quiet: titan.command.ColorToken) titan.command.ColorToken {
    return switch (tone) {
        .quiet => quiet,
        .warning => .warning,
        .danger => .danger,
    };
}

fn meter_width(ctx: *Context) f32 {
    return if (ctx.metrics.unit == .pixel) 24 * ctx.metrics.line / 20 else 3 * ctx.metrics.line;
}

fn draw_meter(ctx: *Context, index: usize, meter: ProviderUsage.Meter, stale: bool) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const width = meter_width(ctx);
    const height: f32 = @floatFromInt(@max(1, ctx.metrics.space(.sm)));
    var tree = elements.open(ctx);
    defer tree.close();
    const track = div().key(index).w(.{ .fixed = width }).h(.{ .fixed = height }).bg(.border)
        .rounded(.round);
    if (!pixels) {
        const used = div().w(.{ .percent = meter.fraction }).h(.grow).bg(.accent).rounded(.round);
        return tree.lower(ctx, track.child(used));
    }
    const box = try tree.begin(ctx, track.tag("usage_meter"));
    defer box.end(ctx);
    const canvas = try titan.canvas_begin(ctx, @src(), .{
        .width = .{ .fixed = width },
        .height = .{ .fixed = height },
    });
    defer titan.canvas_end(ctx);
    if (meter.fraction > 0) {
        const fill: titan.command.ColorToken = if (stale) .muted else switch (meter.tone) {
            .quiet => .muted,
            .warning => .warning,
            .danger => .danger,
        };
        const used = @min(width, @max(height, width * meter.fraction));
        try canvas.draw_rect(.{ .width = used, .height = height }, .{
            .fill = fill,
            .radius = height / 2,
        });
    }
    if (meter.tick) |tick| {
        const tick_width = 1 / @max(1, ctx.metrics.density);
        const x = std.math.clamp(width * tick - tick_width / 2, 0, width - tick_width);
        try canvas.draw_rect(.{ .x = x, .width = tick_width, .height = height }, .{
            .fill = .strong,
        });
    }
}

const POPUP_WIDTH = 280;

/// The usage popover above its chip, its x kept in the status row: the head (the provider's
/// usage and its age), then per window its name and what is used, a bar with a tick where an
/// even spend would be, the pace and the reset. The ChatGPT website: its note and its link.
fn draw_usage_popup(
    usage: *ProviderUsage,
    ctx: *Context,
    chip: titan.metrics.Rect,
    row: titan.metrics.Rect,
) Error!titan.Id {
    const scale = ctx.metrics.line / 20;
    const gap = 6 * scale;
    const pad = 12 * scale;
    const row_height = ctx.label_size(.{}, "").height + 2 * scale;
    const small_height = ctx.label_size(.{ .role = .small }, "").height + 2 * scale;
    const bar_height = 12 * scale;
    const website = usage.website() != null;
    const rows: []const Row = if (usage.snapshot) |*snapshot| snapshot.rows() else &.{};
    var width = POPUP_WIDTH * scale;
    var height = 2 * pad + small_height + 6 * scale;
    if (website) {
        const note_width = ctx.text_size(.small, ProviderUsage.WEBSITE_NOTE).width;
        width = @max(width, note_width + 2 * pad + scale);
        height = 2 * pad + 3 * small_height + 10 * scale;
    } else for (rows, 0..) |*item, index| {
        if (index > 0) height += 10 * scale;
        height += switch (item.data) {
            .balance => row_height,
            .quota => row_height + bar_height + small_height,
        };
    }
    // A stale or unavailable reply is a failed read: the note says why.
    var note_buf: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    const failed_note = if (website) null else usage.notice(&note_buf);
    if (failed_note) |note| {
        width = @max(width, ctx.text_size(.small, note).width + 2 * pad + scale);
        height += small_height + 4 * scale;
    }
    const x = std.math.clamp(chip.x - pad, row.x, @max(row.x + row.width - width, row.x));
    const id = try titan.Overlay.new()
        .layer(CARD_LAYER)
        .origin(.{ .x = x, .y = chip.y - gap - height })
        .card(.{
            .tag = "provider_usage_popover",
            .direction = .column,
            .width = .{ .fixed = width },
            .height = .{ .fixed = height },
            .padding = .md,
            .clip_x = true,
            .clip_y = true,
            .border = .thin,
            .border_color = .border_focus,
            .overlay_border = true,
            .radius = .card,
            .fill = CARD_FILL,
        })
        .begin(ctx, @src());
    defer titan.Overlay.end(ctx);
    var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    var tree = elements.open(ctx);
    defer tree.close();
    {
        var head = try tree.begin(ctx, div().w(.grow).h(.{ .fixed = small_height }).items_center());
        defer head.end(ctx);
        if (website) {
            if (try draw_website_link(ctx, @src(), usage.title(&buffer), .small)) {
                usage.open_website = true;
            }
        } else {
            _ = try titan.label(ctx, @src(), usage.title(&buffer), FAINT);
            try head.lower(ctx, div().w(.grow).h(.grow));
            if (usage.age(&buffer)) |text| _ = try titan.label(ctx, @src(), text, FAINT);
        }
    }
    try Gap.put_h(ctx, @src(), 6 * scale);
    if (website) {
        var note = SMALL;
        note.color = .muted;
        _ = try titan.label(ctx, @src(), ProviderUsage.WEBSITE_NOTE, note);
        try Gap.put_h(ctx, @src(), 4 * scale);
        if (try draw_website_link(ctx, @src(), ProviderUsage.WEBSITE_LABEL, .bold)) {
            usage.open_website = true;
        }
        return id;
    }
    const stale = if (usage.snapshot) |snapshot| snapshot.state != .fresh else true;
    for (rows, 0..) |*item, index| {
        if (index > 0) try tree.lower(ctx, Gap.h(10 * scale).key(index * 2));
        var line: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
        var color: titan.command.ColorToken = .text;
        var compact: ?ProviderUsage.Meter = null;
        if (item.data == .quota) {
            compact = usage.compact(item, &line).meter;
            color = tone_color(compact.?.tone, .text);
        }
        if (stale) color = .muted;
        try tree.lower(ctx, div().key(index * 2 + 1).w(.grow).h(.{ .fixed = row_height })
            .items_center()
            .child(elements.text(ProviderUsage.row_title(item)).text_color(.muted)
                .whitespace_nowrap())
            .child(div().w(.grow).h(.grow))
            .child(elements.text(ProviderUsage.detail(item, &buffer)).text_color(color)
            .whitespace_nowrap()));
        const meter = compact orelse continue;
        try draw_bar(ctx, index, meter, color, .{ .width = width - 2 * pad, .height = bar_height });
        try draw_timing(usage, ctx, item, index, small_height);
    }
    if (failed_note) |text| {
        try Gap.put_h(ctx, @src(), 4 * scale);
        _ = try titan.label(ctx, @src(), text, FAINT);
    }
    return id;
}

/// The popover's bar: a 6 px track, what is used, and a tick at the time gone.
fn draw_bar(
    ctx: *Context,
    index: usize,
    meter: ProviderUsage.Meter,
    color: titan.command.ColorToken,
    size: titan.metrics.Size,
) Error!void {
    const scale = ctx.metrics.line / 20;
    const canvas = try titan.canvas_begin(ctx, @src(), .{
        .key = .{ .number = index },
        .width = .{ .fixed = size.width },
        .height = .{ .fixed = size.height },
    });
    defer titan.canvas_end(ctx);
    const track_height = 6 * scale;
    const track: titan.metrics.Rect = .{
        .y = (size.height - track_height) / 2,
        .width = size.width,
        .height = track_height,
    };
    try canvas.draw_rect(track, .{ .fill = .border, .radius = 3 * scale });
    if (meter.fraction > 0) {
        var used = track;
        used.width = @min(track.width, @max(track.height, track.width * meter.fraction));
        try canvas.draw_rect(used, .{ .fill = color, .radius = 3 * scale });
    }
    const tick = meter.tick orelse return;
    const x = track.width * tick;
    try canvas.draw_rect(.{
        .x = x - 3 * scale,
        .width = 6 * scale,
        .height = size.height,
    }, .{ .fill = .surface });
    try canvas.draw_rect(.{
        .x = x - scale,
        .width = 2 * scale,
        .height = size.height,
    }, .{ .fill = .strong, .radius = scale });
}

fn draw_website_link(
    ctx: *Context,
    src: std.builtin.SourceLocation,
    title: []const u8,
    role: @FieldType(titan.element.LabelOptions, "role"),
) Error!bool {
    const id = try ctx.make_id(src, .none);
    const hit = try titan.element.interact(ctx, src, id, .{});
    try titan.element.box_open(ctx, id, .{
        .semantic = .link,
        .accessible_label = title,
        .states = hit.states(false, false),
        .fill = if (hit.ring or hit.hovered) .hover else .none,
    });
    defer titan.box_end(ctx);
    _ = try titan.label(ctx, src, title, .{ .role = role, .color = .accent });
    return hit.fired();
}

fn draw_timing(
    usage: *const ProviderUsage,
    ctx: *Context,
    row: *const Row,
    index: usize,
    height: f32,
) Error!void {
    var buffer: [ProviderUsage.TEXT_BYTES_MAX]u8 = undefined;
    var tree = elements.open(ctx);
    defer tree.close();
    const id = try ctx.make_id(@src(), .{ .number = index });
    var line = try tree.begin(ctx, div().with_id(id).w(.grow).h(.{ .fixed = height })
        .items_center());
    defer line.end(ctx);
    if (usage.pace_of_row(row)) |pace| {
        var label = SMALL;
        label.color = switch (pace) {
            .ahead => .warning,
            .on_pace => .faint_text,
            .under => .success,
        };
        // A semantic accent can be too close to the card, especially in light themes.
        const theme = &ctx.options.theme;
        const fill = theme.rgba(CARD_FILL);
        if (contrast(theme.rgba(label.color), fill) < 4.5) {
            label.color = .strong;
            if (contrast(theme.rgba(.strong), fill) < 4.5) {
                const black: Rgba = .{ .a = 255 };
                const white: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
                label.ink_override = if (contrast(black, fill) >= 4.5) black else white;
            }
        }
        label.key = .{ .number = index };
        _ = try titan.label(ctx, @src(), ProviderUsage.pace_text(pace), label);
    }
    try line.lower(ctx, div().with_id(try ctx.make_id(@src(), .{ .number = index })).w(.grow)
        .h(.grow));
    if (usage.reset(row, &buffer)) |text| {
        var reset_label = FAINT;
        reset_label.key = .{ .number = index };
        _ = try titan.label(ctx, @src(), text, reset_label);
    }
}

const Rgba = titan.command.Rgba;

// WCAG 2 relative luminance. Convert sRGB channels to linear light before weighting.
fn linear(channel: u8) f64 {
    const v = @as(f64, @floatFromInt(channel)) / 255;
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f64, (v + 0.055) / 1.055, 2.4);
}

fn luminance(c: Rgba) f64 {
    return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b);
}

fn contrast(a: Rgba, b: Rgba) f64 {
    const x = luminance(a);
    const y = luminance(b);
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

test "usage pace: drawn text contrasts with its card in every window theme" {
    const Scene = struct {
        usage: ProviderUsage = .{ .now_ms = 500, .snapshot = .{ .state = .fresh, .count = 1 } },

        pub fn run(scene: *@This(), ctx: *Context) Error!void {
            _ = try draw_usage_popup(&scene.usage, ctx, .{ .y = 400 }, .{ .width = 640 });
        }
    };
    var scene: Scene = .{};
    const snapshot = &scene.usage.snapshot.?;
    snapshot.storage[0] = .{ .label = .{}, .name = .wk, .data = .{
        .quota = .{ .fraction = 0, .reset = 1000, .period = 1000 },
    } };
    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var driver: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1));
    defer driver.deinit();
    for (std.enums.values(titan.themes.ThemeId)) |id| {
        if (!titan.themes.listed(id, .window)) continue;
        ctx.options.theme = titan.themes.theme(id);
        for ([_]@TypeOf(snapshot.state){ .fresh, .stale }) |state| {
            snapshot.state = state;
            const labels = [_][]const u8{ "Under pace", "On pace", "Ahead of pace" };
            for (labels, [_]f64{ 0.1, 0.5, 0.9 }) |label, fraction| {
                snapshot.storage[0].data.quota.fraction = fraction;
                const frame = try titan.renderer.run_frame(ctx, &driver, &scene);
                for (frame.commands, 0..) |cmd, i| {
                    if (cmd.kind != .text) continue;
                    if (!std.mem.eql(u8, frame.bytes(cmd.kind.text.text), label)) continue;
                    // The last rectangle painted under the text is the composited fill
                    // when opaque. Reject transparency rather than silently ignoring it.
                    var fill: ?Rgba = null;
                    for (frame.commands[0..i]) |prior| {
                        if (prior.kind == .rectangle and prior.box.contains(cmd.box.center()))
                            fill = prior.kind.rectangle.color;
                    }
                    const bg = fill orelse return error.MissingCardFill;
                    const ink = cmd.kind.text.color;
                    try std.testing.expectEqual(255, bg.a);
                    try std.testing.expectEqual(255, ink.a);
                    const ratio = contrast(ink, bg);
                    if (ratio < 4.5) std.debug.print("{t} {s}: {d:.2}:1\n", .{ id, label, ratio });
                    try std.testing.expect(ratio >= 4.5);
                    break;
                } else return error.MissingPaceText;
            }
        }
    }
}
