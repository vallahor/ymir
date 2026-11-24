//! The local-folder request on Settings > Skills. The GUI receives it after the frame.
const InstallSkills = @This();
const std = @import("std");
const ymui = @import("ymui");
const controls = @import("settings_controls.zig");

pub const PATH_BYTES_MAX = 4096;
const State = enum { idle, requested, added, failed };

available: bool = false,
state: State = .idle,
bytes: [PATH_BYTES_MAX]u8 = undefined,
len: u32 = 0,
field: ymui.Id = .none,

/// The field stays unchanged until the receiver finishes this request.
pub fn request(install: *const InstallSkills) ?[]const u8 {
    if (install.state != .requested) return null;
    return std.mem.trim(u8, install.bytes[0..install.len], " \t");
}

pub fn finish(install: *InstallSkills, result: enum { added, failed }) void {
    std.debug.assert(install.state == .requested);
    switch (result) {
        .added => {
            install.len = 0;
            install.state = .added;
        },
        .failed => install.state = .failed,
    }
}

pub fn draw(install: *InstallSkills, ctx: *ymui.Context) ymui.context.Error!void {
    std.debug.assert(install.available);
    try controls.section_header(ctx, @src(), "Install skills", .{});
    const note = "Copy skills into ~/.ymir/skills from a folder on this computer.";
    _ = try ymui.label(ctx, @src(), note, .{ .color = .muted, .role = .small });
    _ = try controls.settings_row_begin(ctx, @src(), .{
        .title = "Add a skill",
        .description = "Enter the absolute path to a folder that contains SKILL.md.",
        .control_below = true,
    });
    defer controls.settings_row_end(ctx);
    _ = try ymui.row_begin(ctx, @src(), .{ .width = .grow, .gap = .sm, .align_y = .center });
    defer ymui.row_end(ctx);
    var buffer: ymui.text_input.TextBuffer = .{ .bytes = &install.bytes, .len = install.len };
    const waiting = install.state == .requested;
    const input = try ymui.text_input.text_input(ctx, @src(), &buffer, .{
        .tag = "skill_install_path",
        .accessible_label = "Skill folder path",
        .placeholder = "/path/to/folder",
        .enter = .submit,
        .height = .{ .fixed = ctx.metrics.control_height(.medium) },
        .disabled = waiting,
    });
    install.len = buffer.len;
    install.field = input.id;
    if (input.changed and !waiting) install.state = .idle;
    const source = std.mem.trim(u8, buffer.text(), " \t");
    const enabled = std.fs.path.isAbsolute(source) and !waiting;
    const click = try ymui.button(ctx, @src(), "Add", .{
        .tag = "skill_install_add",
        .disabled = !enabled,
    });
    if (enabled and (click or input.submitted)) {
        install.state = .requested;
        ctx.refresh(@src());
    }
    const feedback: ?struct { text: []const u8, color: ymui.command.ColorToken } =
        switch (install.state) {
            .idle => null,
            .requested => .{ .text = "Adding…", .color = .muted },
            .added => .{ .text = "Added", .color = .success },
            .failed => .{ .text = "Could not add the skill folder", .color = .danger },
        };
    if (feedback) |status| {
        _ = try ymui.label(ctx, @src(), status.text, .{ .color = status.color, .role = .small });
    }
}
