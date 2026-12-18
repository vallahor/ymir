//! StatusCard (L4): a status title, a status badge, a "Watch" toggle and "Retry" and "Dismiss"
//! buttons in the `status_card` recipe of YmirDS. The card keeps its own state per element
//! (watching, retries) and reports what happened this frame. It allocates nothing per frame.

const std = @import("std");
const titan = @import("titan");
const ymir_ds = @import("ymir_ds.zig");

const Ymir = ymir_ds.Ymir;
const YmirDS = ymir_ds.YmirDS;

pub const Part = YmirDS.StatusCardPart;
pub const Variant = YmirDS.StatusCardVariant;
pub const Cx = Ymir.Context;
pub const Overrides = Ymir.PartOverrides(Part);
pub const Slots = Ymir.PartSlots(Part);
pub const a11y_role: titan.command.Semantic = .group;
pub const component_name = "status_card";

/// The status level; it picks the badge variant and the default card variant.
pub const Level = enum(u8) { ok, warn, failed };

pub const Response = union(enum) {
    idle,
    watch_changed: bool,
    /// The retry count after this press.
    retried: u32,
    dismissed,
};

/// Kept per card across frames.
pub const State = struct {
    watching: bool = false,
    retries: u32 = 0,
};

pub const Options = struct {
    title: []const u8,
    status: []const u8,
    level: Level = .ok,
    key: titan.Key = .none,
    variant: ?Variant = null,
    size: ?titan.tokens.ControlSize = null,
    overrides: Overrides = .{},
    slots: Slots = .{},
};

pub fn show(cx: *Cx, src: std.builtin.SourceLocation, options: Options) titan.parts.Error!Response {
    const variant = options.variant orelse switch (options.level) {
        .ok => Variant.standard,
        .warn, .failed => Variant.attention,
    };
    const size = cx.control_size(options.size);
    const interaction: titan.InteractionState = .{ .disabled = cx.scope_disabled() };
    const id = try cx.core.make_id(src, options.key);
    const root = resolve(cx, variant, size, interaction, .root, &options.overrides);
    try cx.core.open_box(id, &root, .{
        .semantic = a11y_role,
        .accessible_label = options.title,
        .tag = component_name,
        .state = interaction,
    });
    defer cx.core.close_box();
    cx.record(id, component_name, @tagName(variant), size, interaction, "root", &root);
    try cx.core.push_element_scope(id);
    defer cx.core.pop_element_scope(id);
    const state = try cx.use_state(State, .{});
    var response: Response = .idle;

    const header = resolve(cx, variant, size, interaction, .header, &options.overrides);
    {
        _ = try cx.core.open_part(@src(), .none, &header);
        defer cx.core.close_box();
        const title = resolve(cx, variant, size, interaction, .title, &options.overrides);
        if (titan.parts.slot_of(Cx, Part, &options.slots, .title)) |slot| {
            try slot.invoke(cx, .{ .part = .title, .style = &title, .state = interaction });
        } else {
            _ = try cx.core.text(@src(), .none, options.title, &title);
        }
        _ = try Ymir.Badge.show(cx, @src(), .{
            .label = options.status,
            .variant = switch (options.level) {
                .ok => .ok,
                .warn => .warn,
                .failed => .failed,
            },
            .size = .sm,
        });
        const watch = try Ymir.Toggle.show(cx, @src(), .{
            .label = "Watch",
            .value = &state.watching,
        });
        if (watch == .changed) response = .{ .watch_changed = watch.checked() };
    }

    const actions = resolve(cx, variant, size, interaction, .actions, &options.overrides);
    {
        _ = try cx.core.open_part(@src(), .none, &actions);
        defer cx.core.close_box();
        const retry = try Ymir.Button.show(cx, @src(), .{
            .label = "Retry",
            .variant = .primary,
            .disabled = !state.watching,
        });
        if (retry.is_pressed()) {
            state.retries += 1;
            response = .{ .retried = state.retries };
        }
        const dismiss = try Ymir.Button.show(cx, @src(), .{
            .label = "Dismiss",
            .variant = .quiet,
        });
        if (dismiss.is_pressed()) response = .dismissed;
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
    return cx.resolve_custom(.status_card, variant, size, interaction, part, caller);
}

const TitleSlot = struct {
    tag: []const u8,

    fn render(
        slot_data: *const TitleSlot,
        cx: *Cx,
        slot: titan.parts.SlotContext(Part),
    ) titan.parts.Error!void {
        const id = try cx.core.make_id(@src(), .none);
        try cx.core.open_box(id, slot.style, .{ .tag = slot_data.tag });
        defer cx.core.close_box();
        _ = try cx.core.text(@src(), .none, "Slot title", slot.style);
    }
};

const SlotApp = struct {
    runtime: *titan.Runtime,
    theme: *const Ymir.Theme,
    title_slot: TitleSlot = .{ .tag = "status_card_title_slot" },

    pub fn run(app: *SlotApp, ctx: *titan.Context) titan.parts.Error!void {
        var frame = app.runtime.begin_frame(ctx, null);
        var cx = Ymir.context(&frame, app.theme);
        _ = try show(&cx, @src(), .{
            .title = "Host",
            .status = "late",
            .level = .warn,
            .overrides = .{ .root = .{ .fill = .{ .extra = .status_ok } } },
            .slots = .{
                .title = titan.parts.make_slot(
                    Cx,
                    Part,
                    TitleSlot,
                    &app.title_slot,
                    TitleSlot.render,
                ),
            },
        });
        _ = app.runtime.end_frame();
    }
};

test "status_card: a part override and a title slot apply" {
    const gpa = std.testing.allocator;
    var runtime: titan.Runtime = try .init(gpa, .{});
    defer runtime.deinit(gpa);
    const source = ymir_ds.targino_source();
    const theme = try Ymir.Theme.compile(&source, .{});
    var app: SlotApp = .{ .runtime = &runtime, .theme = &theme };
    var h: titan.testing.TestHarness(SlotApp) = try .init(gpa, .{});
    defer h.deinit();
    _ = try h.settle(&app);
    try std.testing.expectEqual(1, h.snapshot.count(.by_tag("status_card_title_slot")));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.group, "Host")));
    try std.testing.expectEqual(1, h.snapshot.count(.by_role(.status, "late")));
    const card = for (runtime.inspector.items()) |entry| {
        if (std.mem.eql(u8, entry.component, component_name)) break entry;
    } else return error.TestExpectedCardRecord;
    try std.testing.expectEqualStrings("attention", card.variant);
    try std.testing.expectEqualStrings("status_ok", card.fill_token);
}
