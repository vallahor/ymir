const std = @import("std");
const TextField = @import("kit/text_field.zig");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const Testing = @import("testing.zig").Testing;

const gpa = std.testing.allocator;
const modes = [_]metrics.Metrics{ .cells(60, 30), .pixels(.{ .width = 480, .height = 440 }, 1) };
const Form = @import("form.zig");
const Field = @import("field.zig");
const input = TextField;
const GalleryKit = @import("gallery_kit.zig");

const Screen = struct {
    first: input.TextBuffer,
    last: input.TextBuffer,
    invalid_first: bool = true,
    invalid_last: bool = true,
    stacked: bool = false,
    disabled: bool = false,
    submits: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        var form = try Form.new(.none).tag("form")
            .label_width(if (screen.stacked) null else 8 * ctx.metrics.line)
            .disabled(screen.disabled).begin(ctx, @src());
        try draw_field(ctx, &form, &screen.first, "First", "first", screen.invalid_first);
        try draw_field(ctx, &form, &screen.last, "Last", "last", screen.invalid_last);
        if (try form.end(ctx, @src(), .{ .tag = "submit" })) screen.submits += 1;
    }
};

fn draw_field(
    ctx: *context.Context,
    form: *Form,
    buffer: *input.TextBuffer,
    label: []const u8,
    tag: []const u8,
    invalid: bool,
) context.Error!void {
    const field = try form.field_begin(ctx, @src(), Field.new(.{ .text = tag }).label(label)
        .required(true).error_text(if (invalid) "Required" else ""));
    const result = try TextField.new(.none).value(buffer)
        .tag(tag)
        .invalid(field.invalid)
        .disabled(field.disabled)
        .show(ctx, @src());
    form.field_end(ctx, @src(), .{ .id = result.id, .submitted = result.submitted });
}

// no reference test: `git grep -n "Form.new" a0301b53d -- src` finds no chained builder.
test "ymui form: each builder returns a changed copy" {
    const base = Form.new(.none).tag("form");
    const wide = base.label_width(40).disabled(true).tab_index(2);
    try std.testing.expectEqual(null, base.look.label_width);
    try std.testing.expect(!base.look.disabled);
    try std.testing.expectEqual(0, base.look.tab_index);
    try std.testing.expectEqual(40, wide.look.label_width.?);
    try std.testing.expect(wide.look.disabled);
    try std.testing.expectEqual(2, wide.look.tab_index);
    try std.testing.expectEqualStrings("form", wide.look.tag);
}

test "ymui form: aligns fields and submits from a field or the submit row" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var first_bytes: [32]u8 = undefined;
        var last_bytes: [32]u8 = undefined;
        var screen: Screen = .{ .first = .init(&first_bytes), .last = .init(&last_bytes) };
        _ = try view.settle(ctx, &screen);
        const first_id = ctx.find_tag("first").?;
        const last_id = ctx.find_tag("last").?;
        const first = ctx.box_of(first_id).?;
        const last = ctx.box_of(last_id).?;
        const submit = ctx.box_of(ctx.find_tag("submit").?).?;
        try std.testing.expectEqual(8 * frame_metrics.line + frame_metrics.gap(.md), first.x);
        try std.testing.expectEqual(first.x, last.x);
        try std.testing.expectEqual(first.x, submit.x);
        try std.testing.expect(last.y > first.y and submit.y > last.y);
        try std.testing.expect(std.mem.find(u8, view.recorded(), "\"Required\"") != null);
        try view.click_tag(ctx, "last");
        _ = try view.settle(ctx, &screen);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(0, screen.submits);
        try std.testing.expectEqual(first_id, ctx.focus);
        screen.invalid_first = false;
        try view.click_tag(ctx, "submit");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(0, screen.submits);
        try std.testing.expectEqual(last_id, ctx.focus);
        screen.invalid_last = false;
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(1, screen.submits);
        try view.click_tag(ctx, "submit");
        _ = try view.settle(ctx, &screen);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &screen);
        try view.type_char(' ');
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(4, screen.submits);
        screen.stacked = true;
        screen.disabled = true;
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(0, ctx.box_of(ctx.find_tag("first").?).?.x);
        try view.click_tag(ctx, "submit");
        _ = try view.settle(ctx, &screen);
        try std.testing.expectEqual(4, screen.submits);
    }
}

test "ymui form: the content gallery uses the helpers together" {
    for (modes) |frame_metrics| {
        const ctx = try context.Context.create(gpa, .{ .reduce_motion = true });
        defer ctx.destroy(gpa);
        var view: Testing = .init(gpa, frame_metrics);
        defer view.deinit();
        var gallery: GalleryKit = .{ .page = .content };
        _ = try view.settle(ctx, &gallery);
        try view.click_tag(ctx, "content_copy");
        _ = try view.settle(ctx, &gallery);
        try std.testing.expectEqualStrings("wave 4b", view.clipboard_text());
        try view.click_tag(ctx, "content_submit");
        _ = try view.settle(ctx, &gallery);
        try std.testing.expect(!gallery.content_saved);
        try std.testing.expectEqual(ctx.find_tag("content_path").?, ctx.focus);
        try view.type_char('a');
        _ = try view.settle(ctx, &gallery);
        try view.press_key(.enter, .{});
        _ = try view.settle(ctx, &gallery);
        try std.testing.expect(gallery.content_saved);
        try view.click_tag(ctx, "content_toggle");
        _ = try view.settle(ctx, &gallery);
        try std.testing.expect(gallery.content_toggle);
        try view.click_tag(ctx, "content_remove");
        _ = try view.settle(ctx, &gallery);
        try std.testing.expect(!gallery.content_tag);
    }
}
