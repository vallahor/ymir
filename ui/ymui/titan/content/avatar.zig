//! An identity badge with initials, an optional image, and a bounded group.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const command = @import("ymui").command;
const image = @import("ymui").images;
const metrics = @import("ymui").metrics;
const ids = @import("ymui").id;
const SourceLocation = std.lang.SourceLocation;
const Context = context.Context;
const Error = context.Error;

pub const ITEMS_MAX = 64;
pub const VISIBLE_MAX = 12;
pub const Size = enum { sm, md, lg };

pub const Person = struct {
    initials: []const u8 = "",
    name: []const u8 = "",
    /// Draw a center-cropped circle. The source does not need transparent corners.
    photo: ?command.ImageId = null,
    photo_size: ?metrics.Size = null,
};

pub const AvatarOptions = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    size: Size = .md,
    placeholder: []const u8 = "●",
};

pub const GroupOptions = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    size: Size = .md,
    limit: u8 = 4,
};

/// Neither a badge nor its group takes focus. In cells, show initials instead of a photo.
pub fn avatar(
    ctx: *Context,
    src: SourceLocation,
    person: Person,
    options: AvatarOptions,
) Error!void {
    const size = dimensions(&ctx.metrics, options.size);
    const initials = if (person.initials.len > 0) person.initials else options.placeholder;
    const name = if (person.name.len > 0) person.name else initials;
    const color: command.ColorToken = if (options.disabled) .faint else .strong;
    const id = try ctx.make_id(src, options.key);
    const box: element.BoxOptions = .{
        .tag = options.tag,
        .semantic = .image,
        .accessible_label = name,
        .width = .{ .fixed = size.width },
        .height = .{ .fixed = size.height },
        .align_x = .center,
        .align_y = .center,
        .radius = .pill,
        .fill = .raised,
    };
    if (ctx.metrics.unit == .pixel) if (person.photo) |photo| {
        if (image.placement(size, person.photo_size orelse size, .cover)) |crop| {
            var data = element.box_declaration(ctx, box);
            data.background_color = .{};
            const fallback = try ctx.add_text(initials);
            try ctx.open(id, data, .{
                .semantic = .image,
                .label = try ctx.add_text(name),
                .tag = try ctx.add_tag(id, options.tag),
                .color = .raised,
                .image = .{ .box = crop.box, .payload = .{
                    .source = photo,
                    .uv = crop.uv,
                    .mask = .circle,
                    .color = ctx.options.theme.rgba(.raised),
                    .fallback = .{
                        .text = fallback,
                        .text_size = ctx.text_size(.ui, initials),
                        .text_color = ctx.options.theme.rgba(color),
                        .radius = size.width / 2,
                    },
                } },
            });
            ctx.close();
            return;
        }
    };
    try element.box_open(ctx, id, box);
    defer ctx.close();
    _ = try element.label(ctx, @src(), initials, .{ .color = color, .wrap = .none });
}

/// Show up to `limit` badges and one count badge for the people not shown.
pub fn avatar_group(
    ctx: *Context,
    src: SourceLocation,
    people: []const Person,
    options: GroupOptions,
) Error!void {
    std.debug.assert(people.len <= ITEMS_MAX);
    std.debug.assert(options.limit <= VISIBLE_MAX);
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = "People",
        .align_y = .center,
        .gap = .sm,
    });
    defer ctx.close();
    const visible = @min(people.len, options.limit);
    for (people[0..visible], 0..) |person, index| {
        try avatar(ctx, @src(), person, .{
            .key = .{ .number = index },
            .disabled = options.disabled,
            .size = options.size,
        });
    }
    if (visible < people.len) {
        // At most 64 people: '+' and two digits.
        var buffer: [3]u8 = undefined;
        const count = std.mem.print(&buffer, "+{d}", .{people.len - visible}) catch unreachable;
        try avatar(ctx, @src(), .{ .initials = count }, .{
            .disabled = options.disabled,
            .size = options.size,
        });
    }
}

fn dimensions(frame: *const metrics.Metrics, size: Size) metrics.Size {
    if (frame.unit == .cell) return .{ .width = switch (size) {
        .sm => 3,
        .md => 4,
        .lg => 5,
    }, .height = frame.line };
    const side = frame.control_height(switch (size) {
        .sm => .default,
        .md => .medium,
        .lg => .large,
    });
    return .{ .width = side, .height = side };
}
