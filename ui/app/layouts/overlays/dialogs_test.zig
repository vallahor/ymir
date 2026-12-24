//! Tests for dialog helpers, key navigation, typing guard, pending cancels, and attention alerts.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../../app.zig");
const card_file = @import("card.zig");
const dialogs = @import("dialogs.zig");

const testing = std.testing;
const wire = ymir_client.wire;
const App = app_file.App;
const Context = titan.Context;
const KeyEvent = titan.event.Key;

// reference: src/gui/app_notify_test.odin:7
test "dialogs notify: first look is silent" {
    var w: dialogs.NotifyWatch = .{};
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .dialogs = 1, .settled = 3, .failed = true }, 100),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .dialogs = 1, .settled = 3, .failed = true }, 5000),
    );
    try testing.expectEqual(@as(u64, 0), w.done_at);
}

// reference: src/gui/app_notify_test.odin:16
test "dialogs notify: done announces after grace once" {
    var w: dialogs.NotifyWatch = .{};
    _ = dialogs.notify_step(&w, .{}, 0);
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .busy = true }, 10),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 1 }, 1000),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 1 }, 1000 + dialogs.NOTIFY_DONE_MS - 1),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.done,
        dialogs.notify_step(&w, .{ .settled = 1 }, 1000 + dialogs.NOTIFY_DONE_MS),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 1 }, 9000),
    );
}

// reference: src/gui/app_notify_test.odin:28
test "dialogs notify: done cancelled by running again within grace" {
    var w: dialogs.NotifyWatch = .{};
    _ = dialogs.notify_step(&w, .{}, 0);
    _ = dialogs.notify_step(&w, .{ .settled = 1 }, 1000);
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 1, .busy = true }, 1500),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 1 }, 4000),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 2 }, 5000),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.done,
        dialogs.notify_step(&w, .{ .settled = 2 }, 5000 + dialogs.NOTIFY_DONE_MS),
    );
}

// reference: src/gui/app_notify_test.odin:40
test "dialogs notify: settle while busy announces nothing" {
    var w: dialogs.NotifyWatch = .{};
    _ = dialogs.notify_step(&w, .{}, 0);
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 1, .busy = true }, 1000),
    );
    try testing.expectEqual(@as(u64, 0), w.done_at);
}

// reference: src/gui/app_notify_test.odin:49
test "dialogs notify: abort and exit are silent; failure and input fire at once" {
    var w: dialogs.NotifyWatch = .{};
    _ = dialogs.notify_step(&w, .{}, 0);
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 1, .aborted = true }, 1000),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 1, .aborted = true }, 9000),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.failed,
        dialogs.notify_step(&w, .{ .settled = 2, .failed = true }, 10000),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 2, .failed = true }, 20000),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.input,
        dialogs.notify_step(&w, .{ .settled = 2, .busy = true, .dialogs = 1 }, 20001),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 2, .busy = true, .dialogs = 1 }, 20002),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 3 }, 21000),
    );
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 3, .exited = true }, 30000),
    );
}

// reference: src/gui/app_dialogs.odin:15
test "dialogs: widget mapping, typing guard, capture, focus, and blur" {
    try testing.expectEqual(dialogs.FocusTarget.ask, dialogs.dialog_widget(.select, true));
    try testing.expectEqual(dialogs.FocusTarget.dlg, dialogs.dialog_widget(.select, false));
    try testing.expectEqual(dialogs.FocusTarget.dlg, dialogs.dialog_widget(.confirm, false));
    try testing.expectEqual(dialogs.FocusTarget.dlg_input, dialogs.dialog_widget(.input, false));
    try testing.expectEqual(dialogs.FocusTarget.dlg_editor, dialogs.dialog_widget(.editor, false));
    try testing.expectEqual(dialogs.FocusTarget.dlg, dialogs.dialog_widget(.tool, false));

    try testing.expectEqual(std.math.maxInt(u64), dialogs.dialog_since_typed(0, 500));
    try testing.expectEqual(@as(u64, 400), dialogs.dialog_since_typed(100, 500));

    // Capture allows keys when composer is focused, idle, and no blocking overlay is up.
    try testing.expect(dialogs.dialog_capture(.{
        .has_dialog = true,
        .same_id = true,
        .kind = .confirm,
        .composer_focused = true,
        .typed_ms = 100,
        .now_ms = 100 + dialogs.DIALOG_TYPING_GUARD_MS,
    }));
    // Typing recently in composer blocks dialog capture.
    try testing.expect(!dialogs.dialog_capture(.{
        .has_dialog = true,
        .same_id = true,
        .kind = .confirm,
        .composer_focused = true,
        .typed_ms = 100,
        .now_ms = 300,
    }));
    // Non-empty draft (composing) blocks dialog capture even after idle grace.
    try testing.expect(!dialogs.dialog_capture(.{
        .has_dialog = true,
        .same_id = true,
        .kind = .confirm,
        .composer_focused = true,
        .composing = true,
        .typed_ms = 100,
        .now_ms = 5000,
    }));
    // Status menu open blocks dialog capture.
    try testing.expect(!dialogs.dialog_capture(.{
        .has_dialog = true,
        .same_id = true,
        .kind = .confirm,
        .status_menu_open = true,
        .typed_ms = 100,
        .now_ms = 5000,
    }));

    try testing.expect(dialogs.dialog_keys_live(true, true));
    try testing.expect(!dialogs.dialog_keys_live(true, false));
    try testing.expect(!dialogs.dialog_keys_live(false, true));

    try testing.expect(dialogs.dialog_takes_composer_keys(
        .confirm,
        false,
        true,
        dialogs.DIALOG_TYPING_GUARD_MS,
    ));
    try testing.expect(!dialogs.dialog_takes_composer_keys(.confirm, false, true, 100));

    // Focus blur leaves unrelated focus intact and disarms the dialog.
    const ctx = try Context.create(testing.allocator, .{});
    defer ctx.destroy(testing.allocator);
    ctx.focus = @fromBackingInt(@intCast(42));
    var armed = true;
    dialogs.dialog_blur(ctx, &armed);
    try testing.expectEqual(@as(titan.Id, @fromBackingInt(@intCast(42))), ctx.focus);
    try testing.expect(!armed);
}

// reference: src/gui/app_dialogs.odin:119
test "dialogs: key navigation, Cmd+Enter editor submit, digits, and Esc cancel" {
    const enter: KeyEvent = .{ .action = .press, .code = .enter };
    const cmd_enter: KeyEvent = .{ .action = .press, .code = .enter, .mods = .{ .super = true } };
    const shift_enter: KeyEvent = .{ .action = .press, .code = .enter, .mods = .{ .shift = true } };
    const esc: KeyEvent = .{ .action = .press, .code = .escape };
    const down: KeyEvent = .{ .action = .press, .code = .down };
    const up: KeyEvent = .{ .action = .press, .code = .up };
    const tab: KeyEvent = .{ .action = .press, .code = .tab };

    try testing.expect(dialogs.dialog_pressed(enter, .enter));
    try testing.expect(!dialogs.dialog_pressed(shift_enter, .enter));
    try testing.expect(dialogs.dialog_pressed(cmd_enter, .cmd_enter));
    try testing.expect(!dialogs.dialog_pressed(enter, .cmd_enter));
    try testing.expect(dialogs.dialog_pressed(esc, .escape));

    // Digit selection maps '1'..'9' to 0-based index when in bounds.
    try testing.expectEqual(@as(?u32, 0), dialogs.dialog_digit('1', 3));
    try testing.expectEqual(@as(?u32, 2), dialogs.dialog_digit('3', 3));
    try testing.expectEqual(@as(?u32, null), dialogs.dialog_digit('4', 3));
    try testing.expectEqual(@as(?u32, null), dialogs.dialog_digit('0', 3));

    _ = down;
    _ = up;
    _ = tab;
    // Pure dialog keyboard transition state machine: select navigation, submit, release, cancel.
    var nav = dialogs.DIALOG_NAV_START;
    const Out = dialogs.DialogOut;
    try testing.expectEqual(Out.none, dialogs.dialog_key(.select, false, &nav, .down, 3, false));
    try testing.expectEqual(@as(i32, 0), nav.hi);
    try testing.expectEqual(Out.none, dialogs.dialog_key(.select, false, &nav, .down, 3, false));
    try testing.expectEqual(@as(i32, 1), nav.hi);
    try testing.expectEqual(Out.none, dialogs.dialog_key(.select, false, &nav, .up, 3, false));
    try testing.expectEqual(@as(i32, 0), nav.hi);
    try testing.expectEqual(Out.option, dialogs.dialog_key(.select, false, &nav, .enter, 3, false));
    try testing.expectEqual(Out.release, dialogs.dialog_key(.select, false, &nav, .tab, 3, false));
    try testing.expectEqual(
        Out.cancel,
        dialogs.dialog_key(.select, false, &nav, .escape, 3, false),
    );
    try testing.expectEqual(Out.deny, dialogs.dialog_key(.confirm, false, &nav, .escape, 0, false));
    try testing.expectEqual(Out.allow, dialogs.dialog_key(.confirm, false, &nav, .enter, 0, false));
    try testing.expectEqual(Out.none, dialogs.dialog_key(.editor, false, &nav, .enter, 0, false));
    try testing.expectEqual(
        Out.submit,
        dialogs.dialog_key(.editor, false, &nav, .cmd_enter, 0, false),
    );
    // Held repeat key never submits or cancels.
    try testing.expectEqual(Out.none, dialogs.dialog_key(.confirm, false, &nav, .enter, 0, true));
}

// reference: src/gui/app_dialogs.odin:235
test "dialogs: editor prefill, queue counter, overflow hint, and button layout" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "Main", .status = .idle }});
    try app.set_current("s1");

    const requests = [_]wire.Request{
        .{
            .request = "r1",
            .session = "s1",
            .kind = .editor,
            .title = "Edit commit message",
            .default = .{ .string = "Initial draft" },
        },
        .{
            .request = "r2",
            .session = "s1",
            .kind = .confirm,
            .title = "Second queued request",
        },
    };
    try app.timeline.load(arena, .{
        .snapshot_seq = 1,
        .session = .{ .id = "s1", .title = "Main", .status = .idle, .last_seq = 1 },
        .requests = &requests,
    });
    try testing.expectEqual(@as(u32, 2), card_file.open_request_count(&app.timeline));
    try testing.expectEqualStrings(
        "Second queued request",
        card_file.newest_open_request_title(&app.timeline),
    );

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1280, .height = 800 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &app);
    // Editor prefilled from request.default.
    try testing.expectEqualStrings("Initial draft", app.card.input());
    // Queue counter shows 1/2 when two open requests are stacked.
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "1/2") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Submit  ⌘Enter") != null);
    try testing.expect(std.mem.indexOf(u8, t.recorded(), "Cancel  Esc") != null);
    // Blur restores prompt focus when dialog input is focused.
    if (ctx.find_tag("dlg_editor")) |ed| {
        ctx.focus = ed;
        app.card.armed = true;
        app.card.blur(ctx);
        try testing.expect(!app.card.armed);
        try testing.expectEqual(ctx.find_tag("prompt") orelse .none, ctx.focus);
    }

    // Button layout helper places buttons right-aligned during a frame.
    const Probe = struct {
        w: f32 = 0,
        placed_x: f32 = 0,
        after_x: f32 = 0,

        pub fn run(self: *@This(), c: *Context) titan.context.Error!void {
            self.w = dialogs.button_width(c, "Save", "⌘↵", 1.0);
            var rx: f32 = 400;
            const placed = dialogs.place_button(c, 100, 28, &rx, "Save", "⌘↵", 1.0);
            self.placed_x = placed.x;
            self.after_x = rx;
        }
    };
    var probe: Probe = .{};
    _ = try titan.renderer.run_frame(ctx, &t, &probe);
    try testing.expect(probe.w > 0);
    try testing.expectEqual(@as(f32, 400 - probe.w), probe.placed_x);
    try testing.expectEqual(@as(f32, 400 - probe.w - 8), probe.after_x);
}

// reference: src/gui/app_dialogs.odin:75
test "dialogs: PendingCancels collects open requests and clears on session switch" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .title = "Main", .status = .idle }});
    try app.set_current("s1");

    const requests = [_]wire.Request{
        .{ .request = "r1", .session = "s1", .kind = .confirm, .title = "Delete file?" },
        .{ .request = "r3", .session = "s1", .kind = .input, .title = "Branch name" },
    };
    try app.timeline.load(arena, .{
        .snapshot_seq = 1,
        .session = .{ .id = "s1", .title = "Main", .status = .idle, .last_seq = 1 },
        .requests = &requests,
    });

    const added = app.cancel_all_dialogs();
    try testing.expectEqual(@as(u32, 2), added);
    try testing.expectEqual(app_file.Intent.cancel_dialogs, app.take_intent());
    const slice = app.pending_dialog_cancels.slice();
    try testing.expectEqual(@as(usize, 2), slice.len);
    try testing.expectEqualStrings("s1", slice[0].session());
    try testing.expectEqualStrings("r1", slice[0].request());
    try testing.expectEqualStrings("r3", slice[1].request());
    app.pending_dialog_cancels.clear();
    try testing.expectEqual(@as(usize, 0), app.pending_dialog_cancels.slice().len);
}

// reference: src/gui/app_dialogs.odin:571
test "dialogs: AlertState env override, focus gating, throttling, and body format" {
    try testing.expect(dialogs.window_focused(true, false));
    try testing.expect(dialogs.window_focused(false, true));
    try testing.expect(!dialogs.window_focused(false, false));

    const Mode = ?@import("../../state/state.zig").NotifyMode;
    try testing.expectEqual(@as(Mode, .off), dialogs.AlertState.parse_env("0"));
    try testing.expectEqual(@as(Mode, .off), dialogs.AlertState.parse_env("off"));
    try testing.expectEqual(@as(Mode, .system), dialogs.AlertState.parse_env("1"));
    try testing.expectEqual(@as(Mode, .flash), dialogs.AlertState.parse_env("flash"));
    try testing.expectEqual(@as(Mode, null), dialogs.AlertState.parse_env("unknown"));

    var alert: dialogs.AlertState = .{};
    // Focused foreground session is suppressed.
    try testing.expectEqual(
        dialogs.AlertAction{},
        alert.evaluate(.system, true, false, 1000),
    );
    // Unfocused window gets flash + system notification and updates throttle timestamp.
    try testing.expectEqual(
        dialogs.AlertAction{ .flash = true, .system_notify = true },
        alert.evaluate(.system, false, false, 2000),
    );
    // Within ALERT_THROTTLE_MS, system_notify is throttled while flash remains active.
    try testing.expectEqual(
        dialogs.AlertAction{ .flash = true, .system_notify = false },
        alert.evaluate(.system, false, false, 2500),
    );
    // Flash mode only flashes, never sends system_notify.
    try testing.expectEqual(
        dialogs.AlertAction{ .flash = true, .system_notify = false },
        alert.evaluate(.flash, false, false, 3500),
    );
    // Background tab alert fires even when window is focused.
    try testing.expectEqual(
        dialogs.AlertAction{ .flash = true, .system_notify = true },
        alert.evaluate(.system, true, true, 5000),
    );
    // Env override .off suppresses everything.
    alert.env_override = .off;
    try testing.expectEqual(
        dialogs.AlertAction{},
        alert.evaluate(.system, false, true, 9000),
    );

    var buf: [dialogs.ALERT_BODY_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("Run finished", dialogs.format_alert_body(&buf, .done, ""));
    try testing.expectEqualStrings("Run failed", dialogs.format_alert_body(&buf, .failed, ""));
    try testing.expectEqualStrings(
        "Needs your answer: Allow bash?",
        dialogs.format_alert_body(&buf, .input, "Allow bash?"),
    );
}

test "dialogs: notify_step and notify_tick_session respect attention_only" {
    var w: dialogs.NotifyWatch = .{};
    _ = dialogs.notify_step(&w, .{ .attention_only = true }, 0);
    // Normal settled turn is suppressed when attention_only is true.
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(&w, .{ .settled = 1, .attention_only = true }, 1000),
    );
    try testing.expectEqual(@as(u64, 0), w.done_at);
    try testing.expectEqual(
        dialogs.NotifyKind.none,
        dialogs.notify_step(
            &w,
            .{ .settled = 1, .attention_only = true },
            1000 + dialogs.NOTIFY_DONE_MS + 500,
        ),
    );
    // Pending approval/question dialog still notifies immediately.
    try testing.expectEqual(
        dialogs.NotifyKind.input,
        dialogs.notify_step(&w, .{ .settled = 1, .dialogs = 1, .attention_only = true }, 5000),
    );
    // Failed turn still notifies immediately.
    try testing.expectEqual(
        dialogs.NotifyKind.failed,
        dialogs.notify_step(
            &w,
            .{ .settled = 2, .dialogs = 1, .failed = true, .attention_only = true },
            6000,
        ),
    );
    // notify_tick_session suppresses done notices under attention_only.
    var w2: dialogs.NotifyWatch = .{};
    _ = dialogs.notify_tick_session(&w2, .{ .attention_only = true }, 0, "proj", "", false, null);
    try testing.expectEqual(
        @as(?dialogs.AlertNotice, null),
        dialogs.notify_tick_session(
            &w2,
            .{ .settled = 1, .attention_only = true },
            1000,
            "proj",
            "",
            false,
            null,
        ),
    );
    try testing.expectEqual(
        @as(?dialogs.AlertNotice, null),
        dialogs.notify_tick_session(
            &w2,
            .{ .settled = 1, .attention_only = true },
            1000 + dialogs.NOTIFY_DONE_MS + 100,
            "proj",
            "",
            false,
            null,
        ),
    );
    const alert = dialogs.notify_tick_session(
        &w2,
        .{ .settled = 2, .failed = true, .attention_only = true },
        6000,
        "proj",
        "",
        false,
        null,
    );
    try testing.expect(alert != null);
    try testing.expectEqual(dialogs.NotifyKind.failed, alert.?.kind);
}
