//! The window's local palette controls.
const std = @import("std");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");
const SectionHeader = ymui.components.SectionHeader;
const SettingsRow = ymui.components.SettingsRow;
const WindowThemes = @import("WindowThemes.zig");
const presets = @import("theme_presets.zig");
const Part = WindowThemes.Part;
const ThemeId = ymui.themes.ThemeId;
const Error = ymui.context.Error || std.mem.Allocator.Error;
const FILE_LABELS_MAX = WindowThemes.FILES_MAX;
const PRESETS = std.enums.values(ThemeId);
const ITEMS_MAX = 2 + PRESETS.len + FILE_LABELS_MAX;

pub fn draw(
    ctx: *ymui.Context,
    select: *controls.Select,
    themes: *WindowThemes,
) Error!void {
    try SectionHeader.new("Themes").show(ctx, @src());
    try row(ctx, select, themes, .interface);
    try row(ctx, select, themes, .code);
    if (try ymui.Button.wide(ctx, @src(), "Reload themes", .{ .disabled = themes.io == null })) {
        themes.reload_pending = true;
        ctx.refresh(@src());
    }
    const problem = themes.problem();
    if (problem.len > 0) _ = try ymui.label(ctx, @src(), problem, .{ .color = .warning });
    for (themes.diagnostics.items, 0..) |*diag, index| {
        var text_buffer: [WindowThemes.LABEL_BYTES_MAX + 80]u8 = undefined;
        _ = try ymui.label(ctx, @src(), diag.text(&text_buffer), .{
            .key = .{ .number = @intCast(index) },
            .color = .warning,
        });
    }
}

fn row(
    ctx: *ymui.Context,
    select: *controls.Select,
    themes: *WindowThemes,
    part: Part,
) Error!void {
    const tags = switch (part) {
        .interface => .{ "Interface theme", "theme_ui" },
        .code => .{ "Code theme", "theme_code" },
    };
    const current = themes.selected.get(part);
    const line = try SettingsRow.new(tags[0])
        .key(.{ .number = @backingInt(part) })
        .dirty(current != .inherit)
        .begin(ctx, @src());
    defer SettingsRow.end(ctx);
    const Selection = WindowThemes.Selection;
    var labels: [ITEMS_MAX][]const u8 = undefined;
    var choices: [ITEMS_MAX]Selection = undefined;
    labels[0] = "Server theme";
    labels[1] = presets.CLASSIC_LABEL;
    choices[0] = .inherit;
    choices[1] = .classic;
    var picked: ?u32 = switch (current) {
        .inherit => 0,
        .classic => 1,
        else => null,
    };
    var count: u32 = 2;
    for (themes.entries.items) |*entry| {
        if (!entry.parts.contains(part)) continue;
        if (current == .file and std.mem.eql(u8, current.file.text(), entry.file.text())) {
            picked = count;
        }
        labels[count] = entry.text();
        choices[count] = .{ .file = entry.file };
        count += 1;
    }
    for (PRESETS) |id| {
        if (!ymui.themes.listed(id, .window)) continue;
        if (current == .preset and current.preset == id) picked = count;
        labels[count] = ymui.themes.preset(id).name;
        choices[count] = .{ .preset = id };
        count += 1;
    }
    const next = try controls.select(ctx, @src(), select, labels[0..count], picked, .{
        .tag = tags[1],
        .text = if (picked == null) "Theme not available" else "",
        .width = 220,
    });
    if (line.reset) themes.select(part, .inherit) else if (next) |index| {
        themes.select(part, choices[index]);
    } else return;
    ctx.refresh(@src());
}
