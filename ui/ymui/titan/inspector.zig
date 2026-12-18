//! The inspector: where each drawn part got its look. Each Titan control records one
//! `ProvenanceRecord` per part per frame (component, variant, size, state, part and the tokens of
//! fill, text, border and radius). The names are static `@tagName` text, made at the record
//! edge for display; the inspector never decides on them.

const std = @import("std");
const ymui = @import("ymui");
const tokens = @import("tokens/tokens.zig");
const recipe = @import("recipe.zig");
const state = @import("state.zig");

pub const INSPECTOR_RECORDS_MAX: u32 = 512;

pub const ProvenanceRecord = struct {
    element_id: ymui.Id,
    component: []const u8,
    variant: []const u8,
    size: tokens.ControlSize,
    state: recipe.InteractionState,
    part: []const u8,
    fill_token: []const u8,
    text_token: []const u8,
    border_token: []const u8,
    radius_token: ?tokens.RadiusToken,
    fill: tokens.Rgba,
};

pub const Inspector = struct {
    records: [INSPECTOR_RECORDS_MAX]ProvenanceRecord = undefined,
    len: u32 = 0,
    /// Records past the capacity in this frame.
    dropped: u32 = 0,

    pub fn reset(inspector: *Inspector) void {
        inspector.len = 0;
        inspector.dropped = 0;
    }

    pub fn record(inspector: *Inspector, entry: ProvenanceRecord) void {
        if (inspector.len >= INSPECTOR_RECORDS_MAX) {
            inspector.dropped += 1;
            return;
        }
        inspector.records[inspector.len] = entry;
        inspector.len += 1;
    }

    pub fn items(inspector: *const Inspector) []const ProvenanceRecord {
        return inspector.records[0..inspector.len];
    }

    /// The record of `element_id`; the first one when the element has several parts.
    pub fn find(inspector: *const Inspector, element_id: ymui.Id) ?*const ProvenanceRecord {
        for (inspector.items()) |*entry| {
            if (entry.element_id == element_id) return entry;
        }
        return null;
    }

    /// The innermost recorded part under `point` in the last layout (the last drawn wins).
    pub fn at(
        inspector: *const Inspector,
        ui: *const ymui.Context,
        point: ymui.metrics.Point,
    ) ?*const ProvenanceRecord {
        var i: u32 = inspector.len;
        while (i > 0) {
            i -= 1;
            const entry = &inspector.records[i];
            const target = ui.target_of(entry.element_id) orelse continue;
            if (target.box.contains(point)) return entry;
        }
        return null;
    }

    pub fn dump(inspector: *const Inspector, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (inspector.items()) |entry| {
            try writer.print("{s}.{s} variant={s} size={t} state={x:0>4} " ++
                "fill={s} text={s} border={s} radius={s}\n", .{
                entry.component,
                entry.part,
                entry.variant,
                entry.size,
                entry.state.bits(),
                entry.fill_token,
                entry.text_token,
                entry.border_token,
                if (entry.radius_token) |r| @tagName(r) else "-",
            });
        }
    }
};

/// The display name of a token reference; `Extra` names the design-system roles.
pub fn token_name(comptime Extra: type, ref: recipe.TokenRef) []const u8 {
    return switch (ref.source) {
        .none => "-",
        .literal => "literal",
        .core => @tagName(@as(tokens.ColorRole, @fromBackingInt(@as(u8, @intCast(ref.index))))),
        .extra => extra_name(Extra, ref.index),
    };
}

fn extra_name(comptime Extra: type, index: u16) []const u8 {
    const names = @typeInfo(Extra).@"enum".field_names;
    if (names.len == 0) return "-";
    inline for (std.enums.values(Extra)) |role| {
        if (@backingInt(role) == index) return @tagName(role);
    }
    return "-";
}

/// Every keyed value that lives in `store`, one line each.
pub fn dump_state(
    store: *const state.KeyedStateStore,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    var it = store.iter_live();
    while (it.next()) |entry| {
        try writer.print("{x:0>16} {s} {t} {d}B age={d}{s}\n", .{
            @backingInt(entry.key.id),
            entry.type_name,
            entry.tier,
            entry.size_bytes,
            entry.age_frames,
            if (entry.kept_alive_by_cache) " cached" else "",
        });
    }
}

test "titan: inspector records, finds and names tokens" {
    var inspector: Inspector = .{};
    const id: ymui.Id = @fromBackingInt(77);
    inspector.record(.{
        .element_id = id,
        .component = "button",
        .variant = "primary",
        .size = .md,
        .state = .{ .hovered = true },
        .part = "root",
        .fill_token = token_name(
            enum(u8) { glow },
            .{ .source = .core, .index = @backingInt(tokens.ColorRole.accent_bg) },
        ),
        .text_token = token_name(enum(u8) { glow }, .{ .source = .extra, .index = 0 }),
        .border_token = token_name(enum(u8) { glow }, .{}),
        .radius_token = .md,
        .fill = .{},
    });
    const found = inspector.find(id).?;
    try std.testing.expectEqualStrings("accent_bg", found.fill_token);
    try std.testing.expectEqualStrings("glow", found.text_token);
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try inspector.dump(&writer);
    try std.testing.expectEqualStrings(
        "button.root variant=primary size=md state=0010 " ++
            "fill=accent_bg text=glow border=- radius=md\n",
        writer.buffered(),
    );
}
