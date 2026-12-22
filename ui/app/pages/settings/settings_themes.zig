//! The window's local palette controls and live theme color editor.
const std = @import("std");
const titan = @import("titan");
const elements = titan.elements;
const div = elements.div;
const controls = @import("settings_controls.zig");
const SectionHeader = titan.components.SectionHeader;
const SettingsRow = titan.components.SettingsRow;
const WindowThemes = @import("WindowThemes.zig");
const presets = @import("theme_presets.zig");
const Part = WindowThemes.Part;
const Rgba = titan.command.Rgba;
const ThemeId = titan.themes.ThemeId;
const UiRole = presets.UiRole;
const Error = titan.context.Error || std.mem.Allocator.Error;
const FILE_LABELS_MAX = WindowThemes.FILES_MAX;
const PRESETS = std.enums.values(ThemeId);
const ITEMS_MAX = 2 + PRESETS.len + FILE_LABELS_MAX;

const EDITOR_ROLES = [_]UiRole{
    .canvas,          .surface,    .panel,    .text,         .strong,
    .dim,             .accent,     .tool,     .focus,        .danger,
    .add,             .warn,       .border,   .border_focus, .border_variant,
    .hover,           .sel,        .select,   .input,        .bubble,
    .code,            .faint_text, .faint_ui, .off,          .splitter,
    .pane_border,     .title_bar,  .tab_bar,  .tab_active,   .tab_hover,
    .tab_outline,     .add_bg,     .del_bg,   .add_gut,      .del_gut,
    .diff_select_gut,
};

comptime {
    const all = std.enums.values(UiRole);
    std.debug.assert(EDITOR_ROLES.len == all.len);
    var seen: std.EnumSet(UiRole) = .empty;
    for (EDITOR_ROLES) |role| {
        std.debug.assert(!seen.contains(role));
        seen.insert(role);
    }
}

const EDITOR_PALETTE = [_]Rgba{
    rgb(0x21, 0x19, 0x2b), rgb(0x1e, 0x1e, 0x2e), rgb(0x28, 0x2a, 0x36),
    rgb(0x2e, 0x34, 0x40), rgb(0x1a, 0x1b, 0x26), rgb(0x28, 0x28, 0x28),
    rgb(0x88, 0x75, 0x89), rgb(0xa1, 0x49, 0x5c), rgb(0xc5, 0x8d, 0x5d),
    rgb(0xd1, 0x6d, 0x8a), rgb(0x82, 0xaf, 0x5f), rgb(0x5c, 0xbe, 0xc8),
    rgb(0x6c, 0xa0, 0xe0), rgb(0x89, 0xb4, 0xfa), rgb(0xb4, 0xbe, 0xfe),
    rgb(0xc6, 0x92, 0xe6), rgb(0xe5, 0xc0, 0x7b), rgb(0xd8, 0xde, 0xe9),
};

const RoleTags = struct {
    trigger: []const u8,
    popup: []const u8,
    palette: []const u8,
    hex: []const u8,
};

const ROLE_TAGS: std.EnumArray(UiRole, RoleTags) = blk: {
    var table: std.EnumArray(UiRole, RoleTags) = undefined;
    for (std.enums.values(UiRole)) |role| {
        const name = @tagName(role);
        table.set(role, .{
            .trigger = "theme_color_" ++ name,
            .popup = "theme_color_popup_" ++ name,
            .palette = "theme_color_palette_" ++ name,
            .hex = "theme_color_hex_" ++ name,
        });
    }
    break :blk table;
};

pub fn draw(
    ctx: *titan.Context,
    themes: *WindowThemes,
    base: ThemeId,
) Error!void {
    try SectionHeader.new("Themes").show(ctx, @src());
    try row(ctx, themes, .interface);
    try row(ctx, themes, .code);
    {
        const bar = try elements.open(ctx).begin_and_close(
            ctx,
            div().at(@src()).gap(.sm).items_center(),
        );
        defer bar.end(ctx);
        if (try titan.Button.wide(
            ctx,
            @src(),
            "Reload themes",
            .{ .disabled = themes.io == null },
        )) {
            themes.reload_pending = true;
            ctx.refresh(@src());
        }
        const customize_label = if (themes.editor.open) "Hide colors" else "Customize colors";
        if (try titan.Button.wide(ctx, @src(), customize_label, .{ .tag = "theme_customize" })) {
            themes.editor.open = !themes.editor.open;
            if (!themes.editor.open) themes.editor.open_role = null;
            ctx.refresh(@src());
        }
        if (themes.editor.open) {
            if (try titan.Button.wide(ctx, @src(), "Save", .{
                .tag = "theme_editor_save",
                .disabled = !themes.editor.dirty or themes.io == null,
            })) {
                themes.editor.save_pending = true;
                ctx.refresh(@src());
            }
            if (try titan.Button.wide(ctx, @src(), "Reset", .{
                .tag = "theme_editor_reset",
                .disabled = !themes.editor.dirty,
            })) {
                themes.reset_editor();
                ctx.refresh(@src());
            }
        }
    }
    if (themes.editor.open) {
        switch (themes.editor.status) {
            .none => {},
            .saved => _ = try titan.label(ctx, @src(), "Saved custom.json", .{ .color = .muted }),
            .save_failed => _ = try titan.label(
                ctx,
                @src(),
                "Could not save custom theme.",
                .{ .color = .warning },
            ),
        }
        try editor_rows(ctx, themes, base);
    }
    const problem = themes.problem();
    if (problem.len > 0) _ = try titan.label(ctx, @src(), problem, .{ .color = .warning });
    for (themes.diagnostics.items, 0..) |*diag, index| {
        var text_buffer: [WindowThemes.LABEL_BYTES_MAX + 80]u8 = undefined;
        _ = try titan.label(ctx, @src(), diag.text(&text_buffer), .{
            .key = .{ .number = @intCast(index) },
            .color = .warning,
        });
    }
}

fn editor_rows(ctx: *titan.Context, themes: *WindowThemes, base: ThemeId) Error!void {
    const base_theme = themes.base_interface(base);
    for (EDITOR_ROLES) |role| {
        const override = themes.editor.overrides.get(role);
        var color = override orelse role.read(&base_theme);
        const key: titan.id.Key = .{ .number = @backingInt(role) };
        const line = try SettingsRow.new(role.label())
            .key(key)
            .dirty(override != null)
            .begin(ctx, @src());
        defer SettingsRow.end(ctx);
        const tags = ROLE_TAGS.get(role);
        const picked = try titan.color_picker(ctx, @src(), &color, .{
            .key = key,
            .tag = tags.trigger,
            .popup_tag = tags.popup,
            .palette_tag = tags.palette,
            .hex_tag = tags.hex,
            .side = .below,
            .palette = &EDITOR_PALETTE,
            .channel_controls = true,
        });
        if (picked.opened) themes.editor.open_role = role;
        if (picked.closed and themes.editor.open_role == role) themes.editor.open_role = null;
        if (line.reset) {
            themes.clear_override(role);
            ctx.refresh(@src());
        } else if (picked.changed) {
            themes.set_override(role, color);
            ctx.refresh(@src());
        }
    }
}

fn rgb(r: u8, g: u8, b: u8) Rgba {
    return .{ .r = r, .g = g, .b = b, .a = 255 };
}

fn row(
    ctx: *titan.Context,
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
        if (!titan.themes.listed(id, .window)) continue;
        if (current == .preset and current.preset == id) picked = count;
        labels[count] = titan.themes.preset(id).name;
        choices[count] = .{ .preset = id };
        count += 1;
    }
    var selected: u32 = picked orelse std.math.maxInt(u32);
    const result = try titan.components.Select.new(&selected, labels[0..count])
        .tag(tags[1])
        .width(ctx.metrics.control_width(.long))
        .placeholder("Theme not available")
        .tab_navigates(true)
        .show(ctx, @src());
    if (line.reset) themes.select(part, .inherit) else if (result.changed and selected < count) {
        themes.select(part, choices[selected]);
    } else return;
    ctx.refresh(@src());
}
