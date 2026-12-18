//! ActionRow (L4): a reusable Ymir row with title, optional subtitle, optional status badge,
//! and optional trailing action button or slot in the `action_row` recipe of YmirDS. Allocates
//! nothing per frame.

const std = @import("std");
const titan = @import("titan");
const ymir_ds = @import("ymir_ds.zig");
const StatusBadge = @import("status_badge.zig");

const Ymir = ymir_ds.Ymir;
const YmirDS = ymir_ds.YmirDS;

pub const Part = YmirDS.ActionRowPart;
pub const Variant = YmirDS.ActionRowVariant;
pub const Cx = Ymir.Context;
pub const Overrides = Ymir.PartOverrides(Part);
pub const Slots = Ymir.PartSlots(Part);
pub const a11y_role: titan.command.Semantic = .group;
pub const component_name = "action_row";

pub const Status = struct {
    label: []const u8,
    level: StatusBadge.Level = .neutral,
};

pub const Response = union(enum) {
    idle,
    triggered,
};

pub const Options = struct {
    title: []const u8,
    subtitle: []const u8 = "",
    status: ?Status = null,
    action_label: ?[]const u8 = null,
    action_variant: YmirDS.ButtonVariant = .quiet,
    key: titan.Key = .none,
    tag: []const u8 = "",
    variant: Variant = .standard,
    size: ?titan.tokens.ControlSize = null,
    disabled: bool = false,
    overrides: Overrides = .{},
    slots: Slots = .{},
};

pub fn show(
    cx: *Cx,
    src: std.builtin.SourceLocation,
    options: Options,
) titan.parts.Error!Response {
    const size = cx.control_size(options.size);
    const disabled = options.disabled or cx.scope_disabled();
    const interaction: titan.InteractionState = .{ .disabled = disabled };
    const id = try cx.core.make_id(src, options.key);
    const root = resolve(cx, options.variant, size, interaction, .root, &options.overrides);
    const tag = if (options.tag.len > 0) options.tag else component_name;
    try cx.core.open_box(id, &root, .{
        .semantic = a11y_role,
        .accessible_label = options.title,
        .tag = tag,
        .state = interaction,
    });
    defer cx.core.close_box();
    cx.record(id, component_name, @tagName(options.variant), size, interaction, "root", &root);
    try cx.core.push_element_scope(id);
    defer cx.core.pop_element_scope(id);

    const body = resolve(cx, options.variant, size, interaction, .body, &options.overrides);
    {
        _ = try cx.core.open_part(@src(), .none, &body);
        defer cx.core.close_box();
        const title = resolve(cx, options.variant, size, interaction, .title, &options.overrides);
        if (titan.parts.slot_of(Cx, Part, &options.slots, .title)) |slot| {
            try slot.invoke(cx, .{ .part = .title, .style = &title, .state = interaction });
        } else {
            _ = try cx.core.text(@src(), .none, options.title, &title);
        }
        if (options.subtitle.len > 0) {
            const sub = resolve(
                cx,
                options.variant,
                size,
                interaction,
                .subtitle,
                &options.overrides,
            );
            _ = try cx.core.text(@src(), .none, options.subtitle, &sub);
        }
    }

    var response: Response = .idle;
    const trailing = resolve(
        cx,
        options.variant,
        size,
        interaction,
        .trailing,
        &options.overrides,
    );
    if (titan.parts.slot_of(Cx, Part, &options.slots, .trailing)) |slot| {
        _ = try cx.core.open_part(@src(), .none, &trailing);
        defer cx.core.close_box();
        try slot.invoke(cx, .{ .part = .trailing, .style = &trailing, .state = interaction });
    } else if (options.status != null or options.action_label != null) {
        _ = try cx.core.open_part(@src(), .none, &trailing);
        defer cx.core.close_box();
        if (options.status) |status| {
            _ = try StatusBadge.show(cx, @src(), .{
                .label = status.label,
                .level = status.level,
            });
        }
        if (options.action_label) |action_label| {
            const button = try Ymir.Button.show(cx, @src(), .{
                .label = action_label,
                .variant = options.action_variant,
                .disabled = disabled,
            });
            if (button.is_pressed()) response = .triggered;
        }
    }
    return response;
}

fn resolve(
    cx: *Cx,
    variant: Variant,
    size: titan.tokens.ControlSize,
    interaction: titan.InteractionState,
    part: Part,
    overrides: *const Overrides,
) titan.ResolvedStyle {
    const caller = titan.parts.patch_of(YmirDS.ExtraColorRole, Part, overrides, part);
    return cx.resolve_custom(.action_row, variant, size, interaction, part, caller);
}

const RowApp = struct {
    runtime: *titan.Runtime,
    theme: *const Ymir.Theme,
    triggers: u32 = 0,

    pub fn run(app: *RowApp, ctx: *titan.Context) titan.parts.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ymir.context(&frame, app.theme);
        const resp = try show(&cx, @src(), .{
            .title = "Host socket",
            .subtitle = "Connected over unix domain socket",
            .status = .{ .label = "ok", .level = .ok },
            .action_label = "Reconnect",
        });
        if (resp == .triggered) app.triggers += 1;
        _ = app.runtime.end_frame();
    }
};

test "action_row: renders title, status badge and triggers action button" {
    const gpa = std.testing.allocator;
    for ([_]titan.tokens.Unit{ .pixel, .cell }) |unit| {
        var runtime: titan.Runtime = try .init(gpa, .{});
        defer runtime.deinit(gpa);
        const theme = try ymir_ds.compile_targino(.{ .unit = unit });
        var app: RowApp = .{ .runtime = &runtime, .theme = &theme };
        const metrics: titan.Metrics = switch (unit) {
            .pixel => .pixels(.{ .width = 640, .height = 240 }, 1),
            .cell => .cells(80, 24),
        };
        var h: titan.testing.TestHarness(RowApp) = try .init(gpa, .{ .metrics = metrics });
        defer h.deinit();
        _ = try h.settle(&app);
        try std.testing.expectEqual(1, h.snapshot.count(.by_role(.group, "Host socket")));
        try std.testing.expectEqual(1, h.snapshot.count(.by_role(.status, "ok")));
        _ = try h.click(&app, .by_role(.button, "Reconnect"));
        _ = try h.settle(&app);
        try std.testing.expectEqual(1, app.triggers);
    }
}
