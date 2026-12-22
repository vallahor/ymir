//! Unit tests for headless QA audit verbs (`audit-frame`, `audit-hover-sweep`, `audit-matrix`,
//! `scale`) and script parsing.

const std = @import("std");
const gui = @import("gui");
const headless = gui.headless;
const qa_audit = @import("qa_audit");

const T = std.testing;

test "headless qa: parses audit-frame, audit_frame, audit-hover-sweep, audit-matrix, and scale" {
    const src =
        \\size 1280 800
        \\scale 2
        \\audit-frame
        \\audit_frame
        \\audit-hover-sweep
        \\audit-hover-sweep 32
        \\audit-matrix
        \\audit-matrix 16
        \\quit
    ;
    var diag: headless.Diagnostics = .{};
    var script = try headless.parse(T.allocator, T.io, src, "", &diag);
    defer script.deinit(T.allocator);

    const commands = script.entries.items(.command);
    try T.expectEqual(@as(usize, 9), commands.len);
    try T.expectEqual(headless.Command.audit_frame, commands[2]);
    try T.expectEqual(headless.Command.audit_frame, commands[3]);
    try T.expectEqual(@as(u32, 96), commands[4].audit_hover_sweep);
    try T.expectEqual(@as(u32, 32), commands[5].audit_hover_sweep);
    try T.expectEqual(@as(u32, 48), commands[6].audit_matrix);
    try T.expectEqual(@as(u32, 16), commands[7].audit_matrix);
    try T.expectEqual(@as(f32, 2), commands[1].density);
}

test "headless qa: rejects invalid numeric argument to audit-hover-sweep and audit-matrix" {
    var diag: headless.Diagnostics = .{};
    try T.expectError(
        error.BadArgument,
        headless.parse(T.allocator, T.io, "audit-hover-sweep nope\n", "", &diag),
    );
    try T.expectError(
        error.BadArgument,
        headless.parse(T.allocator, T.io, "audit-matrix nope\n", "", &diag),
    );
}

test "headless qa: audit script fixture parses cleanly" {
    const script_bytes = @embedFile("testdata/headless/qa_audit.txt");
    var diag: headless.Diagnostics = .{};
    var script = try headless.parse(T.allocator, T.io, script_bytes, "", &diag);
    defer script.deinit(T.allocator);

    var saw_frame = false;
    var saw_hover = false;
    var saw_matrix = false;
    for (script.entries.items(.command)) |cmd| {
        switch (cmd) {
            .audit_frame => saw_frame = true,
            .audit_hover_sweep => saw_hover = true,
            .audit_matrix => saw_matrix = true,
            else => {},
        }
    }
    try T.expect(saw_frame);
    try T.expect(saw_hover);
    try T.expect(saw_matrix);
}

test "headless qa: audit_frame and audit_hover_sweep pass on clean default workspace" {
    var h = try qa_audit.Harness.init(T.allocator, .{ .width = 1280, .height = 800 }, 1.0);
    defer h.deinit();
    try qa_audit.setup_scenario(&h, .empty_session);

    const frame_rep = try qa_audit.audit_frame(T.allocator, h.ctx, h.t.frame_metrics, .{});
    try T.expectEqual(@as(u32, 0), frame_rep.duplicate_ids);
    try T.expect(frame_rep.interactive_count > 0);

    const hover_rep = try qa_audit.audit_hover_sweep(
        T.allocator,
        h.ctx,
        h.t.frame_metrics,
        &h,
        .{ .max_hover_targets = 32 },
    );
    try T.expect(hover_rep.hover_targets_swept > 0);
}

test "headless qa: a role target, the layout lint and the focus commands decode" {
    const src =
        \\click "@button:Save as"
        \\expect "@Src: a text"
        \\expect-layout
        \\expect-layout sizes
        \\expect-focus "@text_field:"
        \\expect-value "@text_field:Search" "two words"
        \\expect-tab-walk 4
        \\dump-roles
    ;
    var diag: headless.Diagnostics = .{};
    var script = try headless.parse(T.allocator, T.io, src, "", &diag);
    defer script.deinit(T.allocator);
    try T.expect(script.roles);
    const commands = script.entries.items(.command);
    const target = commands[0].pointer.at.target.role;
    try T.expectEqual(.button, target.role);
    try T.expectEqualStrings("Save as", script.text(target.name));
    try T.expectEqual(.frame, commands[2].expect_layout);
    try T.expectEqual(.sizes, commands[3].expect_layout);
    try T.expectEqual(.text_field, commands[4].expect_focus.role);
    try T.expectEqualStrings("two words", script.text(commands[5].expect_value.value));
    try T.expectEqual(4, commands[6].expect_tab_walk);

    for ([_][]const u8{
        "click \"@knob:Save\"",
        "expect-focus Save",
        "expect-layout wide",
        "expect-value \"@button:Save\"",
        "expect-color \"@button:Save\" #ffffff",
    }) |bad| {
        try T.expectError(error.BadArgument, headless.parse(T.allocator, T.io, bad, "", &diag));
    }
}
