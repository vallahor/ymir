//! Notifications: a bounded queue of toasts and the view that shows it. Each notice has a
//! severity (info, success, warning, danger), a title, a body, an optional action button and a
//! close button. A notice with a duration leaves when its time is over; the pointer over the
//! stack pauses every timer, and the time left is kept. Time is the ui clock (`ui.now_ms`), so a
//! test moves it with a virtual clock; the view asks for a frame at the next due time and draws
//! nothing between. `push` can announce the notice through a `LiveRegion` (warning and danger
//! interrupt), and `NativeNotice` describes a notice for an operating system notification.

const std = @import("std");
const assert = std.debug.assert;
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const core = @import("../core.zig");
const ds = @import("../ds.zig");
const catalog = @import("../controls/catalog.zig");
const live_region = @import("../base/live_region.zig");

pub const NOTICES_MAX: u32 = 8;
pub const TITLE_BYTES_MAX: u32 = 96;
pub const BODY_BYTES_MAX: u32 = 256;
pub const ACTION_BYTES_MAX: u32 = 32;
/// The time a notice stays when the caller gives none.
pub const DURATION_MS_DEFAULT: u32 = 5000;

pub const Error = parts.Error || error{CapacityExceeded};

pub const Severity = enum(u8) {
    info,
    success,
    warning,
    danger,

    pub fn politeness(severity: Severity) live_region.Politeness {
        return switch (severity) {
            .info, .success => .polite,
            .warning, .danger => .assertive,
        };
    }
};

pub const NoticeId = enum(u32) {
    none = std.math.maxInt(u32),
    _,
};

/// What the caller asks to show.
pub const NoticeSpec = struct {
    severity: Severity = .info,
    title: []const u8,
    body: []const u8 = "",
    /// The label of the action button; empty for none.
    action: []const u8 = "",
    /// 0 keeps the notice until the user closes it.
    duration_ms: u32 = DURATION_MS_DEFAULT,
};

pub const Notice = struct {
    id: NoticeId,
    severity: Severity,
    duration_ms: u32,
    /// The time it leaves; 0 for a notice that stays.
    deadline_ms: u64,
    title_len: u8,
    action_len: u8,
    body_len: u16,
    title_bytes: [TITLE_BYTES_MAX]u8,
    body_bytes: [BODY_BYTES_MAX]u8,
    action_bytes: [ACTION_BYTES_MAX]u8,

    pub fn title(notice: *const Notice) []const u8 {
        return notice.title_bytes[0..notice.title_len];
    }

    pub fn body(notice: *const Notice) []const u8 {
        return notice.body_bytes[0..notice.body_len];
    }

    pub fn action(notice: *const Notice) []const u8 {
        return notice.action_bytes[0..notice.action_len];
    }

    /// The notice as an operating system notification; the slices point into the notice.
    pub fn native(notice: *const Notice) NativeNotice {
        return .{
            .id = notice.id,
            .severity = notice.severity,
            .urgency = switch (notice.severity) {
                .info, .success => .normal,
                .warning => .high,
                .danger => .critical,
            },
            .title = notice.title(),
            .body = notice.body(),
            .action = notice.action(),
        };
    }
};

/// A notice for the platform layer to post as a native notification.
pub const NativeNotice = struct {
    pub const Urgency = enum(u8) { normal, high, critical };

    id: NoticeId,
    severity: Severity,
    urgency: Urgency,
    title: []const u8,
    body: []const u8,
    action: []const u8,
};

pub const PushError = error{ TitleTooLong, BodyTooLong, ActionTooLong, EmptyTitle };

pub const Pushed = struct {
    id: NoticeId,
    /// The oldest notice when the queue was full; it left to make room.
    evicted: NoticeId = .none,
};

/// The notices in arrival order, oldest first. No allocation.
pub const NotificationQueue = struct {
    notices: [NOTICES_MAX]Notice = undefined,
    len: u32 = 0,
    next_id: u32 = 0,
    /// Set while the pointer is over the stack: the timers keep their time left.
    paused: bool = false,
    paused_at_ms: u64 = 0,

    pub const empty: NotificationQueue = .{};

    pub fn items(queue: *const NotificationQueue) []const Notice {
        return queue.notices[0..queue.len];
    }

    /// Adds a notice at `now_ms`. A full queue drops its oldest notice. With `live`, the title
    /// (and body) is announced; a full live region keeps the notice and skips the speech.
    pub fn push(
        queue: *NotificationQueue,
        now_ms: u64,
        spec: NoticeSpec,
        live: ?*live_region.LiveRegion,
    ) PushError!Pushed {
        if (spec.title.len == 0) return error.EmptyTitle;
        if (spec.title.len > TITLE_BYTES_MAX) return error.TitleTooLong;
        if (spec.body.len > BODY_BYTES_MAX) return error.BodyTooLong;
        if (spec.action.len > ACTION_BYTES_MAX) return error.ActionTooLong;
        var pushed: Pushed = .{ .id = @fromBackingInt(queue.next_id) };
        queue.next_id = (queue.next_id + 1) % std.math.maxInt(u32);
        if (queue.len == NOTICES_MAX) {
            pushed.evicted = queue.notices[0].id;
            queue.remove_at(0);
        }
        const start_ms = if (queue.paused) queue.paused_at_ms else now_ms;
        var notice: Notice = .{
            .id = pushed.id,
            .severity = spec.severity,
            .duration_ms = spec.duration_ms,
            .deadline_ms = if (spec.duration_ms == 0) 0 else start_ms + spec.duration_ms,
            .title_len = @intCast(spec.title.len),
            .body_len = @intCast(spec.body.len),
            .action_len = @intCast(spec.action.len),
            .title_bytes = undefined,
            .body_bytes = undefined,
            .action_bytes = undefined,
        };
        @memcpy(notice.title_bytes[0..spec.title.len], spec.title);
        @memcpy(notice.body_bytes[0..spec.body.len], spec.body);
        @memcpy(notice.action_bytes[0..spec.action.len], spec.action);
        queue.notices[queue.len] = notice;
        queue.len += 1;
        if (live) |region| announce(region, &queue.notices[queue.len - 1]);
        return pushed;
    }

    /// Removes notice `id`; false when it is not there.
    pub fn dismiss(queue: *NotificationQueue, id: NoticeId) bool {
        const index = queue.index_of(id) orelse return false;
        queue.remove_at(index);
        return true;
    }

    pub fn find(queue: *const NotificationQueue, id: NoticeId) ?*const Notice {
        const index = queue.index_of(id) orelse return null;
        return &queue.notices[index];
    }

    /// Stops or starts the timers. A start moves each deadline by the paused time.
    pub fn set_paused(queue: *NotificationQueue, now_ms: u64, paused: bool) void {
        if (queue.paused == paused) return;
        if (paused) {
            queue.paused = true;
            queue.paused_at_ms = now_ms;
            return;
        }
        assert(now_ms >= queue.paused_at_ms);
        const held = now_ms - queue.paused_at_ms;
        for (queue.notices[0..queue.len]) |*notice| {
            if (notice.deadline_ms != 0) notice.deadline_ms += held;
        }
        queue.paused = false;
    }

    /// Removes the first notice whose time is over at `now_ms`; null when none is due.
    pub fn expire(queue: *NotificationQueue, now_ms: u64) ?NoticeId {
        if (queue.paused) return null;
        for (queue.notices[0..queue.len], 0..) |*notice, index| {
            if (notice.deadline_ms == 0 or notice.deadline_ms > now_ms) continue;
            const id = notice.id;
            queue.remove_at(@intCast(index));
            return id;
        }
        return null;
    }

    /// The next time a notice leaves; null while paused or when no notice has a timer.
    pub fn next_due_ms(queue: *const NotificationQueue) ?u64 {
        if (queue.paused) return null;
        var due: ?u64 = null;
        for (queue.notices[0..queue.len]) |*notice| {
            if (notice.deadline_ms == 0) continue;
            due = if (due) |earlier| @min(earlier, notice.deadline_ms) else notice.deadline_ms;
        }
        return due;
    }

    fn index_of(queue: *const NotificationQueue, id: NoticeId) ?u32 {
        for (queue.notices[0..queue.len], 0..) |*notice, index| {
            if (notice.id == id) return @intCast(index);
        }
        return null;
    }

    fn remove_at(queue: *NotificationQueue, index: u32) void {
        assert(index < queue.len);
        var at = index;
        while (at + 1 < queue.len) : (at += 1) queue.notices[at] = queue.notices[at + 1];
        queue.len -= 1;
    }
};

/// Speaks the title and the body of `notice`; a full live region or a long text skips it.
fn announce(region: *live_region.LiveRegion, notice: *const Notice) void {
    var buffer: [live_region.TEXT_BYTES_MAX]u8 = undefined;
    const text = if (notice.body_len == 0)
        notice.title()
    else
        std.mem.print(&buffer, "{s}: {s}", .{ notice.title(), notice.body() }) catch notice.title();
    _ = region.announce(text, notice.severity.politeness()) catch |err| switch (err) {
        // Speech is a courtesy: the notice stays on screen without it.
        error.TextTooLong => return,
    };
}

pub const NotificationResponse = union(enum) {
    none,
    expired: NoticeId,
    dismissed: NoticeId,
    /// The action button of the notice was pressed; the notice leaves.
    action: NoticeId,
};

pub const Memory = struct {
    stack_id: ymui.Id = .none,
};

pub fn Notifications(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.NotificationsPart;
        pub const Variant = catalog.NotificationsVariant;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        /// Each toast is a status; ymui has no alert role, so a warning or danger toast is a
        /// status whose announcement interrupts (see `Severity.politeness`).
        pub const a11y_role: ymui.command.Semantic = .status;
        pub const component_name = "notifications";
        pub const Response = NotificationResponse;

        pub const Options = struct {
            label: []const u8 = "Notifications",
            queue: *NotificationQueue,
            /// The top-left corner of the stack in the window.
            x: f32 = 16,
            y: f32 = 16,
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            variant: ?Variant = null,
            size: ?tokens.ControlSize = null,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        const Look = struct {
            variant: Variant,
            size: tokens.ControlSize,
        };

        pub fn show(
            cx: *Cx,
            src: std.builtin.SourceLocation,
            options: Options,
        ) Error!NotificationResponse {
            const size = cx.control_size(options.size);
            const variant = options.variant orelse .standard;
            const ui = cx.core.ui;
            const queue = options.queue;
            const id = try cx.core.make_id(src, options.key);
            const memory = try cx.core.state_at(Memory, id, 0, .{});
            const now = ui.now_ms;
            const hovered = if (ui.box_of(memory.stack_id)) |box| ui.pointer_in(box) else false;
            queue.set_paused(now, hovered and queue.len > 0);
            var response: NotificationResponse = .none;
            for (0..NOTICES_MAX) |_| {
                const gone = queue.expire(now) orelse break;
                response = .{ .expired = gone };
            }
            if (queue.next_due_ms()) |due| ui.wake_at(due, @src());
            if (queue.len == 0) {
                memory.stack_id = .none;
                return response;
            }

            const look: Look = .{ .variant = variant, .size = size };
            const interaction: recipe.InteractionState = .{ .hovered = hovered };
            const root = resolve(cx, look, interaction, .root, &options.overrides);
            var card = core.box_options(ui, &root, .{
                .semantic = .group,
                .accessible_label = options.label,
                .tag = options.tag,
                .state = interaction,
            });
            card.key = .{ .number = @backingInt(id) };
            const stack_id = try ymui.layer.Overlay.new()
                .layer(.toast)
                .origin(.{ .x = options.x, .y = options.y })
                .card(card)
                .begin(ui, @src());
            defer ymui.layer.Overlay.end(ui);
            memory.stack_id = stack_id;
            record(cx, look, stack_id, interaction, "root", &root);
            try cx.core.push_element_scope(stack_id);
            defer cx.core.pop_element_scope(stack_id);

            // Draw from a copy: a button press removes its notice from the queue.
            var shown: [NOTICES_MAX]NoticeId = undefined;
            const count = queue.len;
            for (queue.items(), 0..) |*notice, index| shown[index] = notice.id;
            for (shown[0..count]) |notice_id| {
                const notice = queue.find(notice_id) orelse continue;
                const toast_response = try draw_toast(cx, look, &options, notice);
                switch (toast_response) {
                    .none, .expired => {},
                    .dismissed, .action => |gone| {
                        _ = queue.dismiss(gone);
                        // The stack changed after it was drawn.
                        ui.refresh(@src());
                        response = toast_response;
                    },
                }
            }
            return response;
        }

        fn draw_toast(
            cx: *Cx,
            look: Look,
            options: *const Options,
            notice: *const Notice,
        ) Error!NotificationResponse {
            const toast_id = try cx.core.make_id(@src(), .{ .number = @backingInt(notice.id) });
            const state: recipe.InteractionState = .{ .invalid = notice.severity == .danger };
            var toast = resolve(cx, look, state, .toast, &options.overrides);
            toast.border_color = cx.theme.core.semantic.colors.get(severity_color(notice.severity));
            try cx.core.open_box(toast_id, &toast, .{
                .semantic = a11y_role,
                .accessible_label = notice.title(),
                .state = state,
            });
            defer cx.core.close_box();
            record(cx, look, toast_id, state, "toast", &toast);
            try cx.core.push_element_scope(toast_id);
            defer cx.core.pop_element_scope(toast_id);
            if (parts.slot_of(Cx, Part, &options.slots, .toast)) |slot| {
                try slot.invoke(cx, .{ .part = .toast, .style = &toast, .state = state });
            } else {
                const title = resolve(cx, look, state, .title, &options.overrides);
                const title_id = try cx.core.text(@src(), .none, notice.title(), &title);
                record(cx, look, title_id, state, "title", &title);
                if (notice.body_len > 0) {
                    const body = resolve(cx, look, state, .body, &options.overrides);
                    const body_id = try cx.core.text(@src(), .none, notice.body(), &body);
                    record(cx, look, body_id, state, "body", &body);
                }
            }
            var response: NotificationResponse = .none;
            if (notice.action_len > 0) {
                if (try draw_button(cx, look, options, .action, notice.action())) {
                    response = .{ .action = notice.id };
                }
            }
            if (try draw_button(cx, look, options, .close, "Dismiss")) {
                response = .{ .dismissed = notice.id };
            }
            return response;
        }

        /// A button part; true when it was pressed this frame.
        fn draw_button(
            cx: *Cx,
            look: Look,
            options: *const Options,
            part: Part,
            label: []const u8,
        ) Error!bool {
            const button_id = try cx.core.make_id(@src(), .{ .number = @backingInt(part) });
            const status = try cx.core.interact(@src(), button_id, false);
            const state: recipe.InteractionState = .{
                .hovered = status.hovered,
                .active = status.pressed(),
                .focused = status.focused,
                .focus_visible = status.focus_visible,
            };
            const style = resolve(cx, look, state, part, &options.overrides);
            try cx.core.open_box(button_id, &style, .{
                .semantic = .button,
                .accessible_label = label,
                .state = state,
            });
            defer cx.core.close_box();
            record(cx, look, button_id, state, @tagName(part), &style);
            _ = try cx.core.text(@src(), .none, label, &style);
            return status.pressed();
        }

        fn record(
            cx: *Cx,
            look: Look,
            id: ymui.Id,
            interaction: recipe.InteractionState,
            part: []const u8,
            style: *const recipe.ResolvedStyle,
        ) void {
            const variant = @tagName(look.variant);
            cx.record(id, component_name, variant, look.size, interaction, part, style);
        }

        fn resolve(
            cx: *Cx,
            look: Look,
            interaction: recipe.InteractionState,
            part: Part,
            overrides: *const Overrides,
        ) recipe.ResolvedStyle {
            const caller = parts.patch_of(Spec.ExtraColorRole, Part, overrides, part);
            return cx.resolve(
                Spec.NotificationsRecipe,
                &cx.theme.notifications,
                &cx.theme.recipes.notifications,
                look.variant,
                look.size,
                interaction,
                part,
                caller,
            );
        }
    };
}

fn severity_color(severity: Severity) tokens.ColorRole {
    return switch (severity) {
        .info => .info_icon,
        .success => .success_fg,
        .warning => .warning_fg,
        .danger => .danger_fg,
    };
}

const testing = std.testing;

test "titan: notification queue expires on time, pauses and keeps its limit" {
    var queue: NotificationQueue = .empty;
    var region: live_region.LiveRegion = .empty;
    const first = try queue.push(0, .{ .title = "Saved", .duration_ms = 1000 }, &region);
    const second = try queue.push(100, .{
        .severity = .danger,
        .title = "Build failed",
        .body = "3 errors",
        .action = "Open",
        .duration_ms = 0,
    }, &region);
    try testing.expectEqual(1000, queue.next_due_ms().?);
    try testing.expectEqual(null, queue.expire(999));
    // A pause at 500 for 2000 ms moves the deadline to 3000.
    queue.set_paused(500, true);
    try testing.expectEqual(null, queue.expire(2000));
    queue.set_paused(2500, false);
    try testing.expectEqual(3000, queue.next_due_ms().?);
    try testing.expectEqual(first.id, queue.expire(3000).?);
    try testing.expectEqual(null, queue.next_due_ms());
    // The danger notice is announced first: it interrupts.
    const spoken = region.next().?;
    try testing.expectEqualStrings("Build failed: 3 errors", spoken.text());
    const native = queue.find(second.id).?.native();
    try testing.expectEqual(NativeNotice.Urgency.critical, native.urgency);
    try testing.expectEqualStrings("Open", native.action);
    for (0..NOTICES_MAX - 1) |_| _ = try queue.push(4000, .{ .title = "n" }, null);
    const overflow = try queue.push(4000, .{ .title = "last" }, null);
    try testing.expectEqual(second.id, overflow.evicted);
    try testing.expectEqual(NOTICES_MAX, queue.len);
    try testing.expectError(error.EmptyTitle, queue.push(0, .{ .title = "" }, null));
    const long: [TITLE_BYTES_MAX + 1]u8 = @splat('x');
    try testing.expectError(error.TitleTooLong, queue.push(0, .{ .title = &long }, null));
    try testing.expect(queue.dismiss(overflow.id));
    try testing.expect(!queue.dismiss(overflow.id));
}
