//! L1 simulation primitives: a deterministic clock and an input driver that turn closed
//! input operations into the one event contract (`event.EventList`). A test harness, the
//! headless runner and conformance tests share them; nothing here opens a window or reads the
//! real time.

const std = @import("std");
const assert = std.debug.assert;
const event = @import("event.zig");

const Allocator = std.mem.Allocator;
const Point = event.Point;
const Modifiers = event.Modifiers;

const NS_PER_MS: u64 = std.time.ns_per_ms;

/// The default start of a virtual clock: above zero so `0` keeps its "unset" meaning in timers.
pub const VIRTUAL_START_MS: u64 = 1_000_000;

/// How a clock reads time: a virtual value that only `advance` moves, or the real clock plus
/// the skew that `advance` added (`YMIR_HEADLESS_REAL=1`).
pub const ClockMode = enum(u8) { virtual, real };

/// A deterministic clock. Virtual mode holds the time in nanoseconds; real mode holds only the
/// skew, and the caller passes the real reading to `read_ms`.
pub const VirtualClock = struct {
    mode: ClockMode = .virtual,
    virtual_ns: u64 = VIRTUAL_START_MS * NS_PER_MS,
    skew_ns: u64 = 0,

    pub const start: VirtualClock = .{};

    pub fn at_ms(ms: u64) VirtualClock {
        return .{ .virtual_ns = ms *| NS_PER_MS };
    }

    pub fn real(skew_start_ms: u64) VirtualClock {
        return .{ .mode = .real, .virtual_ns = 0, .skew_ns = skew_start_ms *| NS_PER_MS };
    }

    /// The virtual time. Only a virtual clock has one.
    pub fn now_ns(clock: *const VirtualClock) u64 {
        assert(clock.mode == .virtual);
        return clock.virtual_ns;
    }

    pub fn now_ms(clock: *const VirtualClock) u64 {
        return @divFloor(clock.now_ns(), NS_PER_MS);
    }

    /// The app's time in either mode: `real_ms` is the real clock reading (ignored when the
    /// clock is virtual).
    pub fn read_ms(clock: *const VirtualClock, real_ms: u64) u64 {
        return switch (clock.mode) {
            .virtual => clock.now_ms(),
            .real => real_ms +| @divFloor(clock.skew_ns, NS_PER_MS),
        };
    }

    pub fn skew_ms(clock: *const VirtualClock) u64 {
        return @divFloor(clock.skew_ns, NS_PER_MS);
    }

    pub fn advance_ns(clock: *VirtualClock, ns: u64) void {
        switch (clock.mode) {
            .virtual => clock.virtual_ns +|= ns,
            .real => clock.skew_ns +|= ns,
        }
    }

    pub fn advance_ms(clock: *VirtualClock, ms: u64) void {
        clock.advance_ns(ms *| NS_PER_MS);
    }

    /// Moves a virtual clock to `ns`; time never goes back.
    pub fn set_ns(clock: *VirtualClock, ns: u64) void {
        assert(clock.mode == .virtual);
        assert(ns >= clock.virtual_ns);
        clock.virtual_ns = ns;
    }
};

/// The unit of a scroll delta. A pixel delta becomes lines through the driver's line height.
pub const ScrollUnit = enum(u8) { lines, pixels };

/// A key transition. `release` stays in the driver: it ends a held modifier and emits no
/// event, because the event contract has no key release.
pub const KeyTransition = enum(u8) { press, repeat, release };

pub const ThemeMode = enum(u8) { dark, light };
pub const Contrast = enum(u8) { normal, high };

/// An environment change that is not an input event. The harness applies it before the next
/// frame; `resize` also reaches the app as an event.
pub const EnvEvent = union(enum) {
    resize: event.Size,
    scale_factor: f32,
    theme: Theme,
    focus: bool,
    occlusion: bool,
    reduce_motion: bool,

    pub const Theme = struct { mode: ThemeMode, contrast: Contrast = .normal };
};

/// One input operation: a closed set that the driver turns into events.
pub const InputOp = union(enum) {
    set_held_mods: Modifiers,
    key: KeyInput,
    text: []const u8,
    paste: PasteInput,
    ime_preedit: Preedit,
    ime_commit: []const u8,
    ime_cancel,
    pointer_move: PointerMove,
    pointer_press: PointerButton,
    pointer_release: PointerButton,
    scroll: Scroll,
    pinch: event.Pinch,
    drop_file: DropFile,
    env: EnvEvent,

    pub const KeyInput = struct {
        code: event.KeyCode,
        codepoint: u21 = 0,
        mods: Modifiers = .none,
        transition: KeyTransition = .press,
        /// The UTF-8 that the key types; empty for a key that types nothing.
        text: []const u8 = "",
    };
    pub const PasteInput = struct { text: []const u8, truncated: bool = false };
    pub const Preedit = struct { text: []const u8, cursor_bytes: u32 = 0 };
    /// `button` is the held button of a drag, or null; the driver never guesses it.
    pub const PointerMove = struct {
        position: Point,
        mods: Modifiers = .none,
        button: ?event.MouseButton = null,
    };
    pub const PointerButton = struct {
        position: Point,
        button: event.MouseButton = .left,
        mods: Modifiers = .none,
        clicks: u8 = 1,
    };
    /// `dx`/`dy` follow the event contract: dy > 0 scrolls down, dx > 0 scrolls right.
    pub const Scroll = struct {
        position: Point,
        dx: f32 = 0,
        dy: f32 = 0,
        unit: ScrollUnit = .lines,
        mods: Modifiers = .none,
    };
    pub const DropFile = struct {
        path: []const u8,
        position: Point,
        source: event.Drop.Source = .pointer,
    };
};

pub const DragOptions = struct {
    button: event.MouseButton = .left,
    mods: Modifiers = .none,
    steps: u32 = 8,
};

pub const DRAG_STEPS_MAX: u32 = 256;
pub const ENV_QUEUE_MAX: u32 = 64;

pub const Error = event.Error || error{ InvalidUtf8, EnvQueueFull, DragStepsInvalid };

/// Turns `InputOp` values into the events of the next frame. Every emit appends with
/// `EventList.append` (no coalescing), so the list holds exactly the operations in order.
pub const InputDriver = struct {
    events: event.EventList = .empty,
    env_queue: std.ArrayList(EnvEvent) = .empty,
    pointer_position: Point = .{ .x = 0, .y = 0 },
    pressed_button: ?event.MouseButton = null,
    active_mods: Modifiers = .none,
    /// Pixels per line for `ScrollUnit.pixels`.
    line_height_px: f32 = 16,

    pub const empty: InputDriver = .{};

    pub fn deinit(driver: *InputDriver, gpa: Allocator) void {
        driver.events.deinit(gpa);
        driver.env_queue.deinit(gpa);
        driver.* = undefined;
    }

    /// Reserves the queues so that steady-state frames do not allocate.
    pub fn reserve(driver: *InputDriver, gpa: Allocator, events_max: u32) Allocator.Error!void {
        try driver.events.events.ensureTotalCapacity(gpa, events_max);
        try driver.env_queue.ensureTotalCapacity(gpa, ENV_QUEUE_MAX);
    }

    /// Ends a frame: the events and environment changes were taken.
    pub fn clear_frame(driver: *InputDriver) void {
        driver.events.clear();
        driver.env_queue.clearRetainingCapacity();
    }

    pub fn text_of(driver: *const InputDriver, span: event.Span) []const u8 {
        return driver.events.text(span);
    }

    pub fn emit(driver: *InputDriver, gpa: Allocator, op: InputOp) Error!void {
        switch (op) {
            .set_held_mods => |mods| driver.active_mods = mods,
            .key => |k| try driver.emit_key(gpa, k),
            .text => |bytes| try driver.type_utf8(gpa, bytes),
            .paste => |p| {
                const span = try driver.events.append_text(gpa, p.text);
                try driver.push(gpa, .{ .paste = .{ .text = span, .truncated = p.truncated } });
            },
            .ime_preedit => |p| {
                if (!std.unicode.utf8ValidateSlice(p.text)) return error.InvalidUtf8;
                assert(p.cursor_bytes <= p.text.len);
                const span = try driver.events.append_text(gpa, p.text);
                try driver.push(gpa, .{ .compose = .{ .text = span, .cursor = p.cursor_bytes } });
            },
            .ime_commit => |bytes| {
                // The composition ends, then the committed text comes as typed keys.
                if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
                try driver.push(gpa, .{ .compose = .{ .text = .empty } });
                try driver.type_utf8(gpa, bytes);
            },
            .ime_cancel => try driver.push(gpa, .{ .compose = .{ .text = .empty } }),
            .pointer_move => |m| {
                driver.pointer_position = m.position;
                const motion: event.Motion = .{
                    .position = m.position,
                    .mods = join(m.mods, driver.active_mods),
                    .button = m.button,
                };
                try driver.push(gpa, .{ .motion = motion });
            },
            .pointer_press => |p| try driver.emit_button(gpa, p, .press),
            .pointer_release => |p| try driver.emit_button(gpa, p, .release),
            .scroll => |s| {
                driver.pointer_position = s.position;
                const mods = join(s.mods, driver.active_mods);
                const scale: f32 = switch (s.unit) {
                    .lines => 1,
                    .pixels => 1 / @max(driver.line_height_px, 1),
                };
                try driver.push(gpa, .{ .motion = .{ .position = s.position, .mods = mods } });
                const wheel: event.Wheel = .{
                    .position = s.position,
                    .mods = mods,
                    .delta = .{ .x = s.dx * scale, .y = s.dy * scale },
                };
                try driver.push(gpa, .{ .wheel = wheel });
            },
            .pinch => |p| {
                var pinch = p;
                pinch.mods = join(p.mods, driver.active_mods);
                try driver.push(gpa, .{ .pinch = pinch });
            },
            .drop_file => |d| {
                const span = try driver.events.append_text(gpa, d.path);
                const drop: event.Drop = .{
                    .path = span,
                    .position = d.position,
                    .source = d.source,
                };
                try driver.push(gpa, .{ .drop = drop });
            },
            .env => |env| try driver.emit_env(gpa, env),
        }
    }

    pub fn emit_all(driver: *InputDriver, gpa: Allocator, ops: []const InputOp) Error!void {
        for (ops) |op| try driver.emit(gpa, op);
    }

    /// A press, `steps` held-button moves on a straight line, and a release.
    pub fn drag(
        driver: *InputDriver,
        gpa: Allocator,
        from: Point,
        to: Point,
        options: DragOptions,
    ) Error!void {
        if (options.steps == 0 or options.steps > DRAG_STEPS_MAX) return error.DragStepsInvalid;
        const press: InputOp.PointerButton = .{
            .position = from,
            .button = options.button,
            .mods = options.mods,
        };
        try driver.emit(gpa, .{ .pointer_move = .{ .position = from, .mods = options.mods } });
        try driver.emit(gpa, .{ .pointer_press = press });
        for (1..options.steps + 1) |index| {
            const part = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(options.steps));
            const position: Point = .{
                .x = from.x + (to.x - from.x) * part,
                .y = from.y + (to.y - from.y) * part,
            };
            try driver.emit(gpa, .{ .pointer_move = .{
                .position = position,
                .mods = options.mods,
                .button = options.button,
            } });
        }
        var release = press;
        release.position = to;
        try driver.emit(gpa, .{ .pointer_release = release });
    }

    fn push(driver: *InputDriver, gpa: Allocator, data: event.Data) Error!void {
        try driver.events.append(gpa, data);
    }

    fn emit_key(driver: *InputDriver, gpa: Allocator, k: InputOp.KeyInput) Error!void {
        switch (k.transition) {
            // A release ends its held modifiers in the driver; the contract has no release.
            .release => driver.active_mods = without(driver.active_mods, k.mods),
            .press, .repeat => {
                if (!std.unicode.utf8ValidateSlice(k.text)) return error.InvalidUtf8;
                const span: event.Span = if (k.text.len == 0)
                    .empty
                else
                    try driver.events.append_text(gpa, k.text);
                const key: event.Key = .{
                    .code = k.code,
                    .codepoint = k.codepoint,
                    .mods = join(k.mods, driver.active_mods),
                    .action = if (k.transition == .repeat) .repeat else .press,
                    .text = span,
                };
                try driver.push(gpa, .{ .key = key });
            },
        }
    }

    fn emit_button(
        driver: *InputDriver,
        gpa: Allocator,
        p: InputOp.PointerButton,
        action: event.ButtonAction,
    ) Error!void {
        driver.pointer_position = p.position;
        driver.pressed_button = switch (action) {
            .press => p.button,
            .release => null,
        };
        const mouse: event.Mouse = .{
            .button = p.button,
            .action = action,
            .position = p.position,
            .mods = join(p.mods, driver.active_mods),
            .clicks = p.clicks,
        };
        try driver.push(gpa, .{ .mouse = mouse });
    }

    fn emit_env(driver: *InputDriver, gpa: Allocator, env: EnvEvent) Error!void {
        if (driver.env_queue.items.len >= ENV_QUEUE_MAX) return error.EnvQueueFull;
        try driver.env_queue.append(gpa, env);
        switch (env) {
            .resize => |size| try driver.push(gpa, .{ .resize = size }),
            .focus => |focused| try driver.push(gpa, if (focused) .focus_gained else .focus_lost),
            .scale_factor, .theme, .occlusion, .reduce_motion => {},
        }
    }

    /// One key per codepoint, each with its text (the event contract has no text event).
    fn type_utf8(driver: *InputDriver, gpa: Allocator, bytes: []const u8) Error!void {
        const view = std.unicode.Utf8View.init(bytes) catch return error.InvalidUtf8;
        var codepoints = view.iterator();
        for (0..bytes.len) |_| {
            const slice = codepoints.nextCodepointSlice() orelse break;
            const codepoint = std.unicode.utf8Decode(slice) catch return error.InvalidUtf8;
            const span = try driver.events.append_text(gpa, slice);
            const key: event.Key = .{
                .code = .codepoint,
                .codepoint = codepoint,
                .mods = driver.active_mods,
                .text = span,
            };
            try driver.push(gpa, .{ .key = key });
        }
    }
};

fn join(a: Modifiers, b: Modifiers) Modifiers {
    return @bitCast(@as(u8, @bitCast(a)) | @as(u8, @bitCast(b)));
}

fn without(a: Modifiers, b: Modifiers) Modifiers {
    return @bitCast(@as(u8, @bitCast(a)) & ~@as(u8, @bitCast(b)));
}

test "VirtualClock: virtual mode moves only on advance; real mode keeps a skew" {
    var clock: VirtualClock = .at_ms(100);
    try std.testing.expectEqual(100, clock.now_ms());
    clock.advance_ms(16);
    try std.testing.expectEqual(116, clock.now_ms());
    clock.advance_ns(500_000);
    try std.testing.expectEqual(116_500_000, clock.now_ns());
    try std.testing.expectEqual(116, clock.read_ms(9_999));

    var real: VirtualClock = .real(5);
    real.advance_ms(10);
    try std.testing.expectEqual(1_015, real.read_ms(1_000));
    try std.testing.expectEqual(15, real.skew_ms());
}

test "InputDriver: keys, IME, pointer drag, scroll and env become ordered events" {
    const gpa = std.testing.allocator;
    var driver: InputDriver = .empty;
    defer driver.deinit(gpa);

    try driver.emit(gpa, .{ .set_held_mods = .{ .shift = true } });
    try driver.emit(gpa, .{ .key = .{ .code = .codepoint, .codepoint = 'a', .text = "A" } });
    try driver.emit(gpa, .{ .key = .{ .code = .enter, .transition = .release, .mods = .{
        .shift = true,
    } } });
    try driver.emit(gpa, .{ .ime_preedit = .{ .text = "ni", .cursor_bytes = 2 } });
    try driver.emit(gpa, .{ .ime_commit = "你" });
    try driver.drag(gpa, .{ .x = 0, .y = 0 }, .{ .x = 10, .y = 5 }, .{ .steps = 2 });
    const scroll: InputOp.Scroll = .{ .position = .{ .x = 1, .y = 1 }, .dy = 8, .unit = .pixels };
    try driver.emit(gpa, .{ .scroll = scroll });
    try driver.emit(gpa, .{ .env = .{ .resize = .{ .width = 50, .height = 40 } } });
    try std.testing.expectError(error.InvalidUtf8, driver.emit(gpa, .{ .text = "\xff" }));

    const items = driver.events.events.items;
    try std.testing.expectEqual(12, items.len);
    try std.testing.expect(items[0].data.key.mods.shift);
    try std.testing.expectEqualStrings("A", driver.text_of(items[0].data.key.text));
    try std.testing.expectEqualStrings("ni", driver.text_of(items[1].data.compose.text));
    try std.testing.expectEqual(0, items[2].data.compose.text.len);
    try std.testing.expectEqual('你', items[3].data.key.codepoint);
    // The release ended Shift: the committed key has no modifiers.
    try std.testing.expect(!items[3].data.key.mods.shift);
    try std.testing.expectEqual(event.MouseButton.left, items[5].data.mouse.button);
    try std.testing.expectEqual(event.MouseButton.left, items[7].data.motion.button.?);
    try std.testing.expectEqual(10, items[8].data.mouse.position.x);
    try std.testing.expectEqual(0.5, items[10].data.wheel.delta.y);
    try std.testing.expectEqual(50, items[11].data.resize.width);
    try std.testing.expectEqual(1, driver.env_queue.items.len);
    driver.clear_frame();
    try std.testing.expectEqual(0, driver.events.events.items.len);
}
