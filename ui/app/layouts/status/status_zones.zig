//! The three zones of the GUI status row. A zone layout is another view of the format template:
//! the fields before the first fill are the left zone, the fields after the last fill are the
//! right zone and the fields between them are the center zone. The template stays the one saved
//! value, so the customizer and the format field of the settings edit the same setting.
const std = @import("std");
const status_format = @import("status_format.zig");

const assert = std.debug.assert;

pub const StatusZone = enum(u8) {
    left,
    center,
    right,
    hidden,

    pub fn label(zone: StatusZone) []const u8 {
        return switch (zone) {
            .left => "Left",
            .center => "Center",
            .right => "Right",
            .hidden => "Hidden",
        };
    }
};

pub const StatusItem = enum(u8) {
    context,
    tokens,
    cost,
    model,
    effort,
    mode,
    branch,
    host,
    plan,
    workflow,
    more,
    skills,
    usage,

    pub fn label(item: StatusItem) []const u8 {
        return switch (item) {
            .context => "Context",
            .tokens => "Tokens",
            .cost => "Cost",
            .model => "Model",
            .effort => "Effort",
            .mode => "Permission mode",
            .branch => "Git branch",
            .host => "Host link",
            .plan => "Active plan",
            .workflow => "Active workflow",
            .more => "More button",
            .skills => "Skills",
            .usage => "Subscription usage",
        };
    }

    /// The template field that draws the item.
    pub fn field(item: StatusItem) []const u8 {
        return switch (item) {
            .context => "{ctx}",
            .tokens => "{tokens}",
            .cost => "{cost}",
            .model => "{model}",
            .effort => "{thinking}",
            .mode => "{mode}",
            .branch => "{branch}",
            .host => "{host}",
            .plan => "{plan}",
            .workflow => "{workflow}",
            .more => "{more}",
            .skills => "{skills}",
            .usage => "{usage}",
        };
    }

    pub fn of(kind: status_format.Kind) ?StatusItem {
        return switch (kind) {
            .text, .space, .separator, .fill => null,
            .ctx => .context,
            .tokens => .tokens,
            .cost => .cost,
            .model => .model,
            .thinking => .effort,
            .mode => .mode,
            .branch => .branch,
            .host => .host,
            .plan => .plan,
            .workflow => .workflow,
            .more => .more,
            .skills => .skills,
            .usage => .usage,
        };
    }
};

pub const ITEM_COUNT = std.enums.values(StatusItem).len;
const SEPARATOR = " · ";
const FILL = " {fill} ";

/// The longest template a layout writes: each item once, a separator each, and two fills.
pub const TEMPLATE_BYTES_MAX = bytes: {
    var total: usize = 2 * FILL.len;
    for (std.enums.values(StatusItem)) |item| total += item.field().len + SEPARATOR.len;
    break :bytes total;
};

comptime {
    assert(TEMPLATE_BYTES_MAX <= status_format.BYTES_MAX);
}

pub const ZoneLayout = struct {
    zones: std.EnumArray(StatusItem, StatusZone),
    /// The order of the items in the row; an item that moves goes to the end of its new zone.
    order: [ITEM_COUNT]StatusItem,

    pub const default: ZoneLayout = .parse(status_format.DEFAULT);

    /// Reads the zones of a template. Free text and a second use of a field have no zone.
    pub fn parse(template: []const u8) ZoneLayout {
        @setEvalBranchQuota(20_000);
        var line: status_format.Line = .{};
        line.parse(if (template.len == 0) status_format.DEFAULT else template);
        const kinds = line.kinds[0..line.count];
        const first = std.mem.findScalar(status_format.Kind, kinds, .fill) orelse kinds.len;
        const last = std.mem.findScalarLast(status_format.Kind, kinds, .fill) orelse kinds.len;
        var layout: ZoneLayout = .{ .zones = .initFill(.hidden), .order = undefined };
        var count: usize = 0;
        for (kinds, 0..) |kind, index| {
            const item = StatusItem.of(kind) orelse continue;
            if (layout.zones.get(item) != .hidden) continue;
            layout.zones.set(item, if (index < first)
                .left
            else if (index < last)
                .center
            else
                .right);
            layout.order[count] = item;
            count += 1;
        }
        for (std.enums.values(StatusItem)) |item| {
            if (layout.zones.get(item) != .hidden) continue;
            layout.order[count] = item;
            count += 1;
        }
        assert(count == ITEM_COUNT);
        return layout;
    }

    pub fn assign(layout: *ZoneLayout, item: StatusItem, zone: StatusZone) void {
        if (layout.zones.get(item) == zone) return;
        layout.zones.set(item, zone);
        const at = std.mem.findScalar(StatusItem, &layout.order, item).?;
        @memmove(layout.order[at .. ITEM_COUNT - 1], layout.order[at + 1 ..]);
        layout.order[ITEM_COUNT - 1] = item;
    }

    /// The template of the layout; the default layout gives the built-in template.
    pub fn write(layout: *const ZoneLayout, buffer: *[TEMPLATE_BYTES_MAX]u8) []const u8 {
        if (layout.same_row(&.default)) return status_format.DEFAULT;
        var len: usize = 0;
        for ([_]StatusZone{ .left, .center, .right }) |zone| {
            if (zone != .left) append(buffer, &len, FILL);
            var first = true;
            for (layout.order) |item| {
                if (layout.zones.get(item) != zone) continue;
                if (!first) append(buffer, &len, SEPARATOR);
                first = false;
                append(buffer, &len, item.field());
            }
        }
        return buffer[0..len];
    }

    /// The two layouts draw the same row: the order between two zones does not count.
    pub fn same_row(a: *const ZoneLayout, b: *const ZoneLayout) bool {
        for ([_]StatusZone{ .left, .center, .right }) |zone| {
            var a_items: [ITEM_COUNT]StatusItem = undefined;
            var b_items: [ITEM_COUNT]StatusItem = undefined;
            if (!std.mem.eql(StatusItem, a.items(zone, &a_items), b.items(zone, &b_items)))
                return false;
        }
        return true;
    }

    /// The items of `zone` in the order of the row.
    pub fn items(
        layout: *const ZoneLayout,
        zone: StatusZone,
        buffer: *[ITEM_COUNT]StatusItem,
    ) []const StatusItem {
        var count: usize = 0;
        for (layout.order) |item| {
            if (layout.zones.get(item) != zone) continue;
            buffer[count] = item;
            count += 1;
        }
        return buffer[0..count];
    }
};

/// A zone edit writes only fields and two plain fills. True: `template` holds more than that (its
/// own text, a field argument, an unknown or a repeated field, other fills), which an edit drops.
pub fn is_lossy_custom(template: []const u8) bool {
    if (template.len == 0) return false;
    var line: status_format.Line = .{};
    line.parse(template);
    var seen: std.EnumSet(StatusItem) = .empty;
    var fills: u32 = 0;
    for (line.kinds[0..line.count], line.weights[0..line.count], 0..) |kind, weight, index| {
        switch (kind) {
            .text => return true,
            .space, .separator => {},
            .fill => {
                if (weight != 1) return true;
                fills += 1;
            },
            else => {
                const item = StatusItem.of(kind).?;
                if (line.text(index).len > 0 or seen.contains(item)) return true;
                seen.insert(item);
            },
        }
    }
    return fills != 2;
}

fn append(buffer: *[TEMPLATE_BYTES_MAX]u8, len: *usize, text: []const u8) void {
    @memcpy(buffer[len.*..][0..text.len], text);
    len.* += text.len;
}

/// What the row shows of the parts that the app owns; an empty fact has no field in the row.
pub const Facts = struct {
    pub const Fact = enum(u8) { branch, host, plan, workflow };
    const BYTES_MAX = 48;

    bytes: std.EnumArray(Fact, [BYTES_MAX]u8) = .initUndefined(),
    lens: std.EnumArray(Fact, u8) = .initFill(0),

    /// A long text is cut at a character; the row marks the cut.
    pub fn set(facts: *Facts, fact: Fact, text: []const u8) void {
        const bytes = facts.bytes.getPtr(fact);
        if (text.len <= BYTES_MAX) {
            @memcpy(bytes[0..text.len], text);
            facts.lens.set(fact, @intCast(text.len));
            return;
        }
        const mark = "…";
        var end: usize = BYTES_MAX - mark.len;
        while (end > 0 and text[end] & 0xc0 == 0x80) end -= 1;
        @memcpy(bytes[0..end], text[0..end]);
        @memcpy(bytes[end..][0..mark.len], mark);
        facts.lens.set(fact, @intCast(end + mark.len));
    }

    pub fn get(facts: *const Facts, fact: Fact) ?[]const u8 {
        const len = facts.lens.get(fact);
        return if (len == 0) null else facts.bytes.getPtrConst(fact)[0..len];
    }
};

const testing = std.testing;

test "status zones: the default template has its three zones and writes itself" {
    const layout: ZoneLayout = .default;
    try testing.expectEqual(.left, layout.zones.get(.context));
    try testing.expectEqual(.left, layout.zones.get(.cost));
    try testing.expectEqual(.center, layout.zones.get(.more));
    try testing.expectEqual(.right, layout.zones.get(.usage));
    try testing.expectEqual(.hidden, layout.zones.get(.branch));
    var buffer: [TEMPLATE_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings(status_format.DEFAULT, layout.write(&buffer));
    try testing.expect(ZoneLayout.parse("").same_row(&layout));
}

test "status zones: a customized layout survives the template" {
    var layout: ZoneLayout = .default;
    layout.assign(.branch, .right);
    layout.assign(.model, .center);
    layout.assign(.tokens, .hidden);
    var buffer: [TEMPLATE_BYTES_MAX]u8 = undefined;
    const template = layout.write(&buffer);
    try testing.expectEqualStrings(
        "{ctx} · {cost} {fill} {more} · {model} {fill} {usage} · {branch}",
        template,
    );
    const again: ZoneLayout = .parse(template);
    try testing.expectEqual(layout.zones, again.zones);
    try testing.expect(again.same_row(&layout));
}

test "status zones: each item keeps each zone, also in a full or an empty row" {
    for (std.enums.values(StatusZone)) |zone| {
        var layout: ZoneLayout = .default;
        for (std.enums.values(StatusItem)) |item| layout.assign(item, zone);
        var buffer: [TEMPLATE_BYTES_MAX]u8 = undefined;
        const again: ZoneLayout = .parse(layout.write(&buffer));
        for (std.enums.values(StatusItem)) |item| {
            try testing.expectEqual(zone, again.zones.get(item));
        }
    }
}

test "status zones: one fill has no center and no fill is all left" {
    const one: ZoneLayout = .parse("{model}|{cost}");
    try testing.expectEqual(.left, one.zones.get(.model));
    try testing.expectEqual(.right, one.zones.get(.cost));
    const none: ZoneLayout = .parse("{model} {cost}");
    try testing.expectEqual(.left, none.zones.get(.cost));
}

test "status zones: a template that a zone edit would cut is a lossy custom one" {
    for ([_][]const u8{
        "build {model}|{usage:wk}{fill:2}{cost}",
        "build {model}{fill}{more}{fill}{cost}",
        "{model}{fill}{more}{fill}{usage:wk}",
        "{model}{fill}{model}{fill}{cost}",
        "{model}{fill:2}{more}{fill}{cost}",
        "{cache}{fill}{more}{fill}{cost}",
        "{ctx%}{fill}{more}{fill}{cost}",
        "{model}|{cost}",
        "{model} {cost}",
        "{model}|{more}|{usage}|{cost}",
        "\\|{model}|{more}|{cost}",
    }) |template| {
        errdefer std.debug.print("template: {s}\n", .{template});
        try testing.expect(is_lossy_custom(template));
    }
    for ([_][]const u8{
        "",
        status_format.DEFAULT,
        "{ctx} · {cost} {fill} {more} · {model} {fill} {usage} · {branch}",
        "{model}|{more}|{cost}",
    }) |template| {
        errdefer std.debug.print("template: {s}\n", .{template});
        try testing.expect(!is_lossy_custom(template));
    }
}

test "status zones: the template of each layout is not a lossy custom one" {
    var buffer: [TEMPLATE_BYTES_MAX]u8 = undefined;
    for (std.enums.values(StatusZone)) |zone| {
        var layout: ZoneLayout = .default;
        for (std.enums.values(StatusItem)) |item| {
            layout.assign(item, zone);
            try testing.expect(!is_lossy_custom(layout.write(&buffer)));
        }
    }
    const custom: ZoneLayout = .parse("build {model}|{usage:wk}{fill:2}{cost}");
    try testing.expect(!is_lossy_custom(custom.write(&buffer)));
}

test "status zones: a long fact is cut at a character" {
    var facts: Facts = .{};
    try testing.expectEqual(null, facts.get(.branch));
    facts.set(.branch, "feature/" ++ "ééééééééééééééééééééééééééééé");
    const text = facts.get(.branch).?;
    try testing.expect(std.unicode.utf8ValidateSlice(text));
    try testing.expect(std.mem.endsWith(u8, text, "…"));
}
