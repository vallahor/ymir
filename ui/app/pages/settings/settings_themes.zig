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
    if (ctx.metrics.unit == .pixel) try draw_preset_cards(ctx, themes, base);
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
const PresetCard = struct {
    id: []const u8,
    tag: []const u8,
    name: []const u8,
    tone: []const u8,
    selection: WindowThemes.Selection,
    swatches: [3]Rgba,
};

const VISUAL_PRESETS = [_]PresetCard{
    .{
        .id = "targino",
        .tag = "theme_preset_targino",
        .name = "Targino Dark",
        .tone = "Dark",
        .selection = .{ .preset = .targino },
        .swatches = .{ rgb(0x12, 0x11, 0x12), rgb(0x19, 0x13, 0x19), rgb(0xc0, 0x75, 0x85) },
    },
    .{
        .id = "classic",
        .tag = "theme_preset_classic",
        .name = "Classic Dark",
        .tone = "Dark",
        .selection = .classic,
        .swatches = .{ rgb(0x06, 0x07, 0x06), rgb(0x0f, 0x15, 0x16), rgb(0x6c, 0xa0, 0xe0) },
    },
    .{
        .id = "light",
        .tag = "theme_preset_light",
        .name = "Ymir Light",
        .tone = "Light",
        .selection = .{ .preset = .github_light },
        .swatches = .{ rgb(0xeb, 0xee, 0xe8), rgb(0xf7, 0xf9, 0xf6), rgb(0x2c, 0x6c, 0xb8) },
    },
    .{
        .id = "nord",
        .tag = "theme_preset_nord",
        .name = "Nord Dusk",
        .tone = "Dark",
        .selection = .{ .preset = .nord },
        .swatches = .{ rgb(0x13, 0x18, 0x20), rgb(0x18, 0x1f, 0x29), rgb(0x88, 0xc0, 0xd0) },
    },
    .{
        .id = "paper",
        .tag = "theme_preset_paper",
        .name = "Warm Paper",
        .tone = "Light",
        .selection = .{ .preset = .flexoki_light },
        .swatches = .{ rgb(0xf6, 0xf4, 0xef), rgb(0xfc, 0xfb, 0xf8), rgb(0xa3, 0x6a, 0x35) },
    },
};

fn selection_matches(
    current: WindowThemes.Selection,
    target: WindowThemes.Selection,
    base: ThemeId,
) bool {
    if (std.meta.eql(current, target)) return true;
    return current == .inherit and switch (target) {
        .preset => |id| id == base,
        else => false,
    };
}

fn draw_preset_cards(
    ctx: *titan.Context,
    themes: *WindowThemes,
    base: ThemeId,
) Error!void {
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    const current = themes.selected.get(.interface);
    const swatch_h = ctx.metrics.px(18, 1);
    const accent_w = ctx.metrics.px(18, 2);

    var wrap_tree = elements.open(ctx);
    const wrap = try wrap_tree.begin_free(ctx, div().at(@src())
        .tag("theme_preset_grid").flex_col().w(.grow).p(.sm).gap(.sm)
        .rounded(.card).border_1().fill_override(tokens.surface_2)
        .border_rgba(tokens.border_soft));
    defer wrap.end(ctx);

    _ = try titan.label(ctx, @src(), "Theme Presets", .{
        .role = .small,
        .ink_override = tokens.strong,
    });

    const narrow = controls.column_width(ctx) < ctx.metrics.px(520, 40);
    const per_row: usize = if (narrow) 2 else VISUAL_PRESETS.len;
    var start: usize = 0;
    while (start < VISUAL_PRESETS.len) : (start += per_row) {
        const end = @min(start + per_row, VISUAL_PRESETS.len);
        var r_tree = elements.open(ctx);
        const r = try r_tree.begin_free(ctx, div().at(@src()).key(start)
            .flex_row().w(.grow).gap(.xs));
        defer r.end(ctx);

        for (VISUAL_PRESETS[start..end], start..) |card, idx| {
            const active = selection_matches(current, card.selection, base);
            const card_id = try ctx.make_id(@src(), .{ .number = idx });
            const hit = try titan.element.interact(ctx, @src(), card_id, .{ .tab = null });
            const card_bg = if (active)
                tokens.selection
            else if (hit.hovered)
                tokens.hover
            else
                tokens.canvas;
            const card_border = if (active)
                tokens.border_focus
            else if (hit.hovered)
                tokens.border
            else
                tokens.border_soft;

            {
                var c_tree = elements.open(ctx);
                const c = try c_tree.begin_free(ctx, div().at(@src()).with_id(card_id)
                    .hit(hit).tag(card.tag).semantic(.button).accessible_label(card.name)
                    .flex_col().w(.grow).p(.xs).gap(.xs)
                    .rounded(.field).border_1()
                    .fill_override(card_bg).border_rgba(card_border));
                defer c.end(ctx);

                // 3-band live color swatch bar
                {
                    var sw_tree = elements.open(ctx);
                    const sw = try sw_tree.begin_free(ctx, div().at(@src())
                        .flex_row().w(.grow).h(.{ .fixed = swatch_h })
                        .rounded(.inner).border_1().overflow_hidden()
                        .border_rgba(tokens.border_soft)
                        .child(div().w(.grow).h(.grow).fill_override(card.swatches[0]))
                        .child(div().w(.grow).h(.grow).fill_override(card.swatches[1]))
                        .child(
                        div().w(.{ .fixed = accent_w }).h(.grow).fill_override(card.swatches[2]),
                    ));
                    defer sw.end(ctx);
                }

                _ = try titan.label(ctx, @src(), card.name, .{
                    .role = .small,
                    .ink_override = tokens.strong,
                    .wrap = .none,
                });
                _ = try titan.label(ctx, @src(), if (active) "Active" else card.tone, .{
                    .role = .small,
                    .ink_override = if (active) tokens.accent else tokens.muted,
                    .wrap = .none,
                });
            }
            if (hit.fired()) {
                themes.select(.interface, card.selection);
                ctx.refresh(@src());
            }
        }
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
