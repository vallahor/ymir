//! Where the machine takes its power from, read from the OS with no subprocess and no
//! allocation. The window reads it now and then and slows decorative animation on battery.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("sdl");

pub const PowerSource = enum(u8) { ac, battery, low_power, unknown };

/// The least time between two probes: the OS calls are cheap, but not free on each frame.
pub const PROBE_INTERVAL_MS: u64 = 30_000;

/// The power source of the machine now. SDL reads the battery state on each OS (IOKit on
/// macOS, `GetSystemPowerStatus` on Windows, `/sys/class/power_supply` on Linux); the OS
/// low-power switch, when it is on, wins over it.
pub fn probe(io: std.Io) PowerSource {
    const source = from_sdl(c.SDL_GetPowerInfo(null, null));
    const low_power = switch (builtin.os.tag) {
        .macos => Darwin.low_power_mode(),
        .windows => Windows.battery_saver(),
        .linux => linux_low_power_profile(io),
        else => false,
    };
    return combine(source, low_power);
}

/// The source from the SDL battery state.
pub fn from_sdl(state: c.SDL_PowerState) PowerSource {
    return switch (state) {
        c.SDL_POWERSTATE_ON_BATTERY => .battery,
        c.SDL_POWERSTATE_NO_BATTERY, c.SDL_POWERSTATE_CHARGING, c.SDL_POWERSTATE_CHARGED => .ac,
        else => .unknown,
    };
}

/// The OS low-power switch wins over the battery state.
pub fn combine(source: PowerSource, low_power: bool) PowerSource {
    return if (low_power) .low_power else source;
}

/// The Linux ACPI platform profile, when the firmware has one: "low-power" is the saver.
fn linux_low_power_profile(io: std.Io) bool {
    var buffer: [64]u8 = undefined;
    // No profile file: the firmware does not report one, and the battery state stays.
    const text = std.Io.Dir.cwd().readFile(io, "/sys/firmware/acpi/platform_profile", &buffer) catch
        return false;
    return is_low_power_profile(text);
}

/// The platform profiles that save power; any other profile keeps the battery state.
const LOW_POWER_PROFILES: std.StaticStringMap(void) = .initComptime(.{
    .{ "low-power", {} },
    .{ "quiet", {} },
});

fn is_low_power_profile(text: []const u8) bool {
    return LOW_POWER_PROFILES.has(std.mem.trim(u8, text, " \t\r\n"));
}

/// `NSProcessInfo.lowPowerModeEnabled` (macOS 12 and later).
const Darwin = if (builtin.os.tag == .macos) struct {
    extern "c" fn objc_getClass(name: [*:0]const u8) ?*anyopaque;
    extern "c" fn sel_registerName(name: [*:0]const u8) *anyopaque;
    extern "c" fn objc_msgSend() void;

    fn low_power_mode() bool {
        const class = objc_getClass("NSProcessInfo") orelse return false;
        const send_obj: *const fn (*anyopaque, *anyopaque) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        const send_bool: *const fn (*anyopaque, *anyopaque) callconv(.c) bool =
            @ptrCast(&objc_msgSend);
        const responds: *const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.c) bool =
            @ptrCast(&objc_msgSend);
        const info = send_obj(class, sel_registerName("processInfo")) orelse return false;
        const selector = sel_registerName("isLowPowerModeEnabled");
        if (!responds(info, sel_registerName("respondsToSelector:"), selector)) return false;
        return send_bool(info, selector);
    }
} else struct {};

/// `SYSTEM_POWER_STATUS.SystemStatusFlag` bit 0: the battery saver is on.
const Windows = if (builtin.os.tag == .windows) struct {
    const SystemPowerStatus = extern struct {
        ac_line_status: u8,
        battery_flag: u8,
        battery_life_percent: u8,
        system_status_flag: u8,
        battery_life_time: u32,
        battery_full_life_time: u32,
    };

    extern "kernel32" fn GetSystemPowerStatus(
        status: *SystemPowerStatus,
    ) callconv(.winapi) std.os.windows.BOOL;

    fn battery_saver() bool {
        var status: SystemPowerStatus = undefined;
        if (GetSystemPowerStatus(&status) == .FALSE) return false;
        return status.system_status_flag & 1 != 0;
    }
} else struct {};

test "power: the SDL battery state and the OS saver make one source" {
    const expect = std.testing.expectEqual;
    if (comptime builtin.os.tag == .windows) _ = &Windows.battery_saver;
    try expect(PowerSource.battery, from_sdl(c.SDL_POWERSTATE_ON_BATTERY));
    try expect(PowerSource.ac, from_sdl(c.SDL_POWERSTATE_NO_BATTERY));
    try expect(PowerSource.ac, from_sdl(c.SDL_POWERSTATE_CHARGING));
    try expect(PowerSource.ac, from_sdl(c.SDL_POWERSTATE_CHARGED));
    try expect(PowerSource.unknown, from_sdl(c.SDL_POWERSTATE_UNKNOWN));
    try expect(PowerSource.unknown, from_sdl(c.SDL_POWERSTATE_ERROR));
    try expect(PowerSource.low_power, combine(.ac, true));
    try expect(PowerSource.battery, combine(.battery, false));
    try std.testing.expect(is_low_power_profile("low-power\n"));
    try std.testing.expect(!is_low_power_profile("balanced\n"));
}
