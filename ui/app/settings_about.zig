//! GUI component credits from THIRD_PARTY.md, the font and icon notices under ui/gui,
//! and the palette notices under licenses/. The build installs the full notices separately.
const ymui = @import("ymui");

const CREDITS = [_][]const u8{
    "Clay: Zlib",
    "SDL3: Zlib",
    "stb_truetype: MIT or public domain",
    "Source Sans 3: OFL-1.1",
    "Source Code Pro: OFL-1.1",
    "Lucide icons: ISC",
    "Feather subset: MIT",
    "Octicons: MIT",
    "JetBrains icons: Apache-2.0 and MIT",
    "Catppuccin palette: MIT",
    "Rosé Pine palette: MIT",
    "Nord palette: MIT",
    "Dracula palette: MIT",
    "Kanagawa palette: MIT",
    "Everforest palette: MIT",
    "One Dark palette: MIT",
    "Solarized palette: MIT",
    "GitHub palette: MIT",
    "Tokyo Night palette: Apache-2.0",
    "Gruvbox palette: MIT",
};

pub fn draw(ctx: *ymui.Context, row_height: f32, rows: u16, opened: bool) ymui.context.Error!void {
    _ = try ymui.row_begin(ctx, @src(), .{
        .width = .grow,
        .height = .{ .fixed = row_height },
        .padding_x = .sm,
        .gap = .md,
        .align_y = .center,
    });
    _ = try ymui.label(ctx, @src(), "About", .{ .role = .bold, .tag = "settings_page" });
    _ = try ymui.label(ctx, @src(), "Component licenses", .{ .color = .muted });
    ymui.row_end(ctx);

    const list = try ymui.scroll.scroll_list_begin(ctx, @src(), CREDITS.len, .{
        .tag = "about_credits",
        .rows = rows,
        .reveal = 0,
        .force_reveal = opened,
        .row_height = row_height,
    });
    defer ymui.scroll.scroll_list_end(ctx);
    for (CREDITS[list.first..list.end], list.first..) |credit, at| {
        _ = try ymui.row_begin(ctx, @src(), .{
            .key = .{ .number = @intCast(at) },
            .width = .grow,
            .height = .{ .fixed = row_height },
            .padding_x = .sm,
            .align_y = .center,
        });
        _ = try ymui.label(ctx, @src(), credit, .{ .wrap = .none });
        ymui.row_end(ctx);
    }
}
