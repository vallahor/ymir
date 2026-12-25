//! A file or media attachment. The caller handles open, retry and remove events.
const std = @import("std");
const context = @import("ymui").context;
const command = @import("ymui").command;
const element = @import("ymui").element;
const component = @import("ymui").component;
const IconButton = @import("../controls/icon_button.zig");
const progress = @import("progress.zig");
const badge = @import("badges.zig");
const Badge = @import("kit_badge.zig");
const image = @import("ymui").images;
const Key = @import("ymui").id.Key;
const Space = @import("ymui").metrics.Space;
const themes = @import("ymui").themes;

pub const Kind = enum {
    file,
    image,
    video,
    audio,
    archive,

    /// Maps an attachment kind to its unified inline `ChipKind` (spec 1.2).
    pub fn chip_kind(kind: Kind) badge.ChipKind {
        return switch (kind) {
            .image => .image,
            .file, .video, .audio, .archive => .file,
        };
    }

    fn icon(kind: Kind) command.Icon {
        return switch (kind) {
            .file => .file,
            .image => .layout_grid,
            .video => .stacked,
            .audio => .mic,
            .archive => .archive,
        };
    }
};

pub const State = union(enum) { pending, uploading: ?f32, done, failed };
pub const Variant = enum { chip, card };

/// The renderer owns the image. Cells use the attachment's kind icon instead.
pub const Preview = struct {
    source: image.ImageId,
    source_size: ?@import("ymui").metrics.Size = null,
    alt: []const u8 = "",
};

/// Optional non-interactive content. The slot fits its contents up to two text lines.
pub const Content = struct {
    draw: *const fn (*context.Context, ContentState) context.Error!void,
    align_x: element.Align = .start,
};

pub const ContentState = struct {
    color: command.ColorToken,
    state: State,
};

pub const AttachmentOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    kind: Kind = .file,
    /// Byte size, when known.
    size: ?u64 = null,
    description: []const u8 = "",
    preview: ?Preview = null,
    content: ?Content = null,
    state: State = .done,
    variant: Variant = .chip,
    axis: element.Direction = .row,
    width: element.Sizing = .fit,
    openable: bool = false,
    removable: bool = false,
    retryable: bool = false,
    disabled: bool = false,
    tab_index: u16 = 0,
};

pub const Result = struct { opened: bool = false, removed: bool = false, retried: bool = false };

pub fn attachment(
    ctx: *context.Context,
    src: std.lang.SourceLocation,
    name: []const u8,
    options: AttachmentOptions,
) context.Error!Result {
    const id = try ctx.make_id(src, options.key);
    // The separate controls consume their events first. Their ids live in this scope.
    const pixel = ctx.metrics.unit == .pixel;
    const chip_failed = options.variant == .chip and options.state == .failed and !options.disabled;
    const danger_bc: ?badge.BadgeColors = if (pixel and chip_failed)
        badge.badge_colors(.danger, themes.tokens_of(&ctx.options.theme))
    else
        null;
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .accessible_label = name,
        .semantic = if (options.openable) .button else .group,
        .width = options.width,
        .align_x = if (compact_card(options)) .center else .start,
        .direction = .column,
        .gap = .sm,
        .padding = if (options.variant == .card) .md else .sm,
        .insets = compact_ink_insets(ctx, options),
        .fill = if (options.variant == .card) .surface else .raised,
        .fill_override = if (danger_bc) |bc| bc.bg else null,
        .border = if (options.variant == .card or chip_failed) .thin else .none,
        .border_color = if (chip_failed) .danger else .border,
        .border_override = if (danger_bc) |bc| bc.border else null,
        .overlay_border = true,
        .radius = if (options.variant == .card) .card else .chip,
        .clip_x = true,
    });
    defer element.box_end(ctx);
    var result = try header(ctx, name, options, id);
    if (upload_rows(options)) try upload_metadata(ctx, options);
    if (failed_card(options)) try failed_status(ctx, options);
    if (options.content) |content| try draw_content(ctx, content, options);
    if (options.state == .uploading) {
        try progress.progress_bar(ctx, @src(), options.state.uploading, .{
            .tag = "attachment_progress",
            .width = .grow,
            .disabled = options.disabled,
        });
    }
    if (options.openable) {
        const hit = try element.interact(ctx, src, id, .{
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        });
        result.opened = hit.fired();
    }
    return result;
}

fn upload_rows(options: AttachmentOptions) bool {
    return options.axis == .row and options.state == .uploading;
}

fn failed_card(options: AttachmentOptions) bool {
    return options.variant == .card and options.axis == .row and options.state == .failed;
}

fn media_card(options: AttachmentOptions) bool {
    if (options.variant != .card or options.axis != .row) return false;
    return options.preview != null or options.kind == .image;
}

fn compact_card(options: AttachmentOptions) bool {
    return options.width == .fit and (failed_card(options) or media_card(options));
}

fn compact_ink_insets(ctx: *const context.Context, options: AttachmentOptions) element.Insets {
    if (ctx.metrics.unit != .pixel or !compact_card(options)) return .{};
    // The compact close glyph has room inside its hit box. The file glyph also has a
    // leading bearing. Trim the box insets so the painted edges have the same inset.
    if (media_card(options)) return .{ .right = .xs, .bottom = .picker_tail };
    return .{ .left = .toolbar_pad, .right = .xs, .top = .picker_tail };
}

fn secondary_trailing(ctx: *const context.Context, options: AttachmentOptions) Space {
    if (ctx.metrics.unit != .pixel or !compact_card(options)) return .none;
    // Center the caption and status against the whole card, not the biased header insets.
    return if (media_card(options)) .toolbar_pad else .sm;
}

fn header(
    ctx: *context.Context,
    name: []const u8,
    options: AttachmentOptions,
    id: @import("ymui").id.Id,
) context.Error!Result {
    _ = try element.box_begin(ctx, @src(), .{
        .width = if (compact_card(options)) .fit else .grow,
        .gap = .sm,
        .align_y = if (upload_rows(options) or failed_card(options)) .center else .start,
    });
    defer element.box_end(ctx);
    try media_and_details(ctx, name, options, id);
    var result: Result = .{};
    if (options.retryable and options.state == .failed) {
        result.retried = try IconButton.button(ctx, @src(), .refresh, .{
            .tag = "attachment_retry",
            .accessible_label = "Retry attachment",
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        });
    }
    if (options.removable) result.removed = try remove_action(ctx, options);
    return result;
}

fn remove_action(ctx: *context.Context, options: AttachmentOptions) context.Error!bool {
    if (compact_card(options)) {
        return IconButton.button(ctx, @src(), .close, .{
            .tag = "attachment_remove",
            .accessible_label = "Remove attachment",
            .size = .compact,
            .icon_size = badge.CHIP_ICON_SIZE,
            .disabled = options.disabled,
            .tab_index = options.tab_index,
        });
    }
    return IconButton.button(ctx, @src(), .close, .{
        .tag = "attachment_remove",
        .accessible_label = "Remove attachment",
        .align_x = if (upload_rows(options) or media_card(options) or failed_card(options))
            .end
        else
            .center,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
    });
}

fn media_and_details(
    ctx: *context.Context,
    name: []const u8,
    options: AttachmentOptions,
    id: @import("ymui").id.Id,
) context.Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .width = if (compact_card(options)) .fit else .grow,
        .direction = options.axis,
        .align_y = .center,
        .gap = .sm,
    });
    defer element.box_end(ctx);
    const color: command.ColorToken = if (options.disabled) .faint else .muted;
    try draw_media(ctx, name, options, color);
    if (upload_rows(options)) {
        try file_name(ctx, name, options, id);
    } else {
        try details(ctx, name, options, color, id);
    }
}

fn draw_media(
    ctx: *context.Context,
    name: []const u8,
    options: AttachmentOptions,
    color: command.ColorToken,
) context.Error!void {
    if (ctx.metrics.unit == .pixel) {
        if (options.preview) |preview| {
            const line = ctx.metrics.line;
            const vertical = options.axis == .column;
            _ = try image.image(ctx, @src(), .{
                .tag = "attachment_preview",
                .source = preview.source,
                .source_size = preview.source_size,
                .fit = .cover,
                .alt = if (preview.alt.len != 0) preview.alt else name,
                .width = line * (if (vertical) @as(f32, 4) else @as(f32, 2)),
                .height = line * (if (vertical) @as(f32, 3) else @as(f32, 2)),
                .disabled = options.disabled,
            });
            return;
        }
    }
    const is_failed_chip = options.variant == .chip and
        options.state == .failed and !options.disabled;
    const icon = options.kind.icon();
    const chip_pixel = ctx.metrics.unit == .pixel and
        options.variant == .chip and !options.disabled;
    const icon_ink: ?command.Rgba = if (chip_pixel) blk: {
        const sem = themes.tokens_of(&ctx.options.theme);
        break :blk if (is_failed_chip)
            sem.badge_danger_fg
        else
            options.kind.chip_kind().icon_color(sem);
    } else null;
    _ = try element.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .icon_size = if (options.variant == .chip or compact_card(options))
            badge.CHIP_ICON_SIZE
        else
            .normal,
        .color = if (is_failed_chip) .danger else color,
        .ink_override = icon_ink,
        .wrap = .none,
    });
}

fn draw_content(
    ctx: *context.Context,
    content: Content,
    options: AttachmentOptions,
) context.Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .tag = "attachment_content",
        .width = .grow,
        .height_max = ctx.metrics.line * 2,
        .direction = .column,
        .align_x = content.align_x,
        .padding_right = if (content.align_x == .center) secondary_trailing(ctx, options) else null,
        .clip_x = true,
        .clip_y = true,
    });
    defer element.box_end(ctx);
    try content.draw(ctx, .{
        .color = if (options.disabled) .faint else .text,
        .state = options.state,
    });
}

fn upload_metadata(ctx: *context.Context, options: AttachmentOptions) context.Error!void {
    if (options.size == null and options.description.len == 0) return;
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .gap = .xs,
        .align_x = .center,
        .align_y = .center,
    });
    defer element.box_end(ctx);
    const color: command.ColorToken = if (options.disabled) .faint else .muted;
    const label: element.LabelOptions = .{ .role = .small, .color = color, .wrap = .none };
    if (options.size) |size| {
        var buffer: [32]u8 = undefined;
        const bytes = std.mem.print(&buffer, "{d}", .{size}) catch unreachable;
        _ = try element.label(ctx, @src(), bytes, label);
        _ = try element.label(ctx, @src(), "B", label);
    }
    if (options.description.len > 0) _ = try element.label(ctx, @src(), options.description, label);
}

fn file_name(
    ctx: *context.Context,
    name: []const u8,
    options: AttachmentOptions,
    id: @import("ymui").id.Id,
) context.Error!void {
    _ = try element.label(ctx, @src(), name, .{
        .color = if (options.disabled) .faint else .strong,
        .mods = .{ .underline = options.openable and !options.disabled and
            ctx.focus == id and ctx.tabs.visible },
        .wrap = .none,
    });
}

fn details(
    ctx: *context.Context,
    name: []const u8,
    options: AttachmentOptions,
    color: command.ColorToken,
    id: @import("ymui").id.Id,
) context.Error!void {
    const centered = failed_card(options) and !media_card(options) and !compact_card(options);
    _ = try element.box_begin(ctx, @src(), .{
        .width = if (centered) .grow else .fit,
        .align_x = if (centered) .center else .start,
        .direction = .column,
        .gap = if (media_card(options)) .none else .xs,
    });
    defer element.box_end(ctx);
    try file_name(ctx, name, options, id);
    if (options.size) |size| {
        var buffer: [32]u8 = undefined;
        const size_text = std.mem.print(&buffer, "{d} B", .{size}) catch unreachable;
        _ = try element.label(ctx, @src(), size_text, .{
            .color = color,
            .role = .small,
            .wrap = .none,
        });
    }
    if (options.description.len != 0) _ = try element.label(ctx, @src(), options.description, .{
        // Body ink stays quieter than the strong file name and reads on the card surface.
        .color = if (media_card(options) and !options.disabled) .text else color,
        .role = if (media_card(options)) .ui else .small,
        .wrap = .none,
    });
    switch (options.state) {
        .done, .uploading => {},
        .pending => try Badge.draw(ctx, @src(), "Pending", .{ .disabled = options.disabled }),
        .failed => if (!failed_card(options)) try failed_badge(ctx, options),
    }
}

fn failed_status(ctx: *context.Context, options: AttachmentOptions) context.Error!void {
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .align_x = .center,
        .padding_right = secondary_trailing(ctx, options),
    });
    defer element.box_end(ctx);
    try failed_badge(ctx, options);
}

fn failed_badge(ctx: *context.Context, options: AttachmentOptions) context.Error!void {
    try Badge.draw(ctx, @src(), "Failed", .{
        .tag = "attachment_failed",
        .tone = .danger,
        .disabled = options.disabled,
    });
}
