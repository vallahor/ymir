//! Exercise window.run, not a second scheduler. Run via tools/gui_pacing_probe.zig.
const std = @import("std");
const c = @import("sdl");
const gui = @import("gui");
const ymui = @import("ymui");
const Renderer = gui.window.Renderer;
const Phase = enum { background, hidden, restored };
const RESTORE_LIMIT_MS = 250;
const ControlError = error{
    HideFailed,
    NotHidden,
    QueueRejected,
    ExposeNotDrained,
    HiddenBuild,
    HiddenPresent,
    RestoreFailed,
};

const Screen = struct {
    r: *Renderer,
    phase: Phase = .background,
    builds: u32 = 0,
    bg_frames: u32 = 0,
    last_ms: u64 = 0,
    min_gap_ms: u64 = std.math.maxInt(u64),
    hide_builds: u32 = 0,
    hide_presents: u64 = 0,
    hide_ms: u64 = 0,
    restore_ms: u64 = 0,
    restore_delay: ?u64 = null,
    fail: ?ControlError = null,
    finished: std.atomic.Value(bool) = .init(false),

    pub fn run(s: *Screen, ctx: *ymui.Context) !void {
        const flags = c.SDL_GetWindowFlags(s.r.window);
        s.builds += 1;
        switch (s.phase) {
            .background => {
                if (flags & (c.SDL_WINDOW_INPUT_FOCUS | c.SDL_WINDOW_HIDDEN |
                    c.SDL_WINDOW_MINIMIZED) != 0) return error.NotBackground;
                if (s.bg_frames > 0) {
                    s.min_gap_ms = @min(s.min_gap_ms, ctx.now_ms - s.last_ms);
                    if (s.r.last_paint.dirty_tiles == 0) return error.ScreenNotDirty;
                }
                s.last_ms = ctx.now_ms;
                s.bg_frames += 1;
            },
            .hidden => {}, // Count even a single hidden rebuild; check at restore.
            .restored => if (s.restore_delay == null) {
                s.restore_delay = ctx.now_ms - s.restore_ms;
            },
        }
        std.debug.print("build={d} phase={t} start_ms={d} previous_present={d} dirty={d}\n", .{
            s.builds, s.phase, ctx.now_ms, s.r.presents, s.r.last_paint.dirty_tiles,
        });
        _ = try ymui.label(ctx, @src(), if (s.builds % 2 == 0) "even" else "odd", .{});
        // The deadline is already due. The production loop must still enforce its floor.
        ctx.wake_at(ctx.now_ms, @src());
    }

    fn window_event(s: *Screen, kind: u32) !void {
        var event = std.mem.zeroes(c.SDL_Event);
        event.window.type = kind;
        event.window.windowID = c.SDL_GetWindowID(s.r.window);
        if (!c.SDL_PushEvent(&event)) return error.QueueRejected;
    }

    fn control(s: *Screen, action: Action) ControlError!void {
        switch (action) {
            .hide => {
                if (!c.SDL_HideWindow(s.r.window)) return error.HideFailed;
                s.hide_builds = s.builds;
                s.hide_presents = s.r.presents;
                s.hide_ms = s.r.now_ms();
                s.phase = .hidden;
            },
            .expose => {
                if (c.SDL_GetWindowFlags(s.r.window) & c.SDL_WINDOW_HIDDEN == 0)
                    return error.NotHidden;
                try s.window_event(c.SDL_EVENT_WINDOW_EXPOSED);
            },
            .restore => {
                s.restore_ms = s.r.now_ms();
                std.debug.print("hidden_ms={d} builds={d} presents={d} expose_pending={any}\n", .{
                    s.restore_ms - s.hide_ms,       s.builds - s.hide_builds,
                    s.r.presents - s.hide_presents, c.SDL_HasEvent(c.SDL_EVENT_WINDOW_EXPOSED),
                });
                if (c.SDL_HasEvent(c.SDL_EVENT_WINDOW_EXPOSED)) return error.ExposeNotDrained;
                if (s.builds != s.hide_builds) return error.HiddenBuild;
                if (s.r.presents != s.hide_presents) return error.HiddenPresent;
                if (!c.SDL_ShowWindow(s.r.window)) return error.RestoreFailed;
                s.phase = .restored;
            },
            .close => try s.window_event(c.SDL_EVENT_WINDOW_CLOSE_REQUESTED),
        }
    }
};

const Action = enum { hide, expose, restore, close };
const Request = struct { screen: *Screen, action: Action };

fn dispatch(arg: ?*anyopaque) callconv(.c) void {
    const req: *const Request = @ptrCast(@alignCast(arg.?));
    req.screen.control(req.action) catch |err| {
        if (req.screen.fail == null) req.screen.fail = err;
    };
}

// Window operations, frame observations and the renderer stay on the main thread.
// This thread only requests transitions; it never calls draw or wakes a frame clock.
fn drive(screen: *Screen) void {
    defer screen.finished.store(true, .release);
    for (std.enums.values(Action), [_]u32{ 800, 80, 160, RESTORE_LIMIT_MS + 50 }) |action, delay| {
        c.SDL_Delay(delay);
        var request: Request = .{ .screen = screen, .action = action };
        if (!c.SDL_RunOnMainThread(dispatch, &request, true)) return;
    }
}

pub fn main(init: std.process.Init) !void {
    var r: Renderer = undefined;
    try r.init(init.gpa, init.io, .{ .width = 400, .height = 240 });
    defer r.deinit();
    if (!c.SDL_SetWindowFocusable(r.window, false)) return error.FocusPolicyFailed;
    const ctx = try ymui.Context.create(init.gpa, r.display.context_options());
    defer ctx.destroy(init.gpa);
    var screen: Screen = .{ .r = &r };
    std.debug.print("pacing sdl_window={d}\n", .{c.SDL_GetWindowID(r.window)});
    const driver = try std.Thread.spawn(.{}, drive, .{&screen});
    defer {
        // Also release the synchronous callbacks if the screen failed during a frame.
        while (!screen.finished.load(.acquire)) {
            c.SDL_PumpEvents();
            c.SDL_Delay(2);
        }
        driver.join();
    }
    _ = try gui.window.run(&r, ctx, &screen, null, null, null);
    if (screen.fail) |err| return err;
    const delay = screen.restore_delay orelse return error.NoRestoreBuild;
    std.debug.print("background_frames={d} min_gap_ms={d} restore_ms={d} presents={d}\n", .{
        screen.bg_frames, screen.min_gap_ms, delay, r.presents,
    });
    if (screen.bg_frames < 6) return error.TooFewDirtyFrames;
    if (screen.min_gap_ms < 33) return error.BackgroundTooFast;
    if (delay > RESTORE_LIMIT_MS) return error.RestoreTooLate;
    if (r.presents <= screen.hide_presents) return error.NoRestorePresent;
}
