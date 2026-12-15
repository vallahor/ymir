//! Admission for tool children. The session harness owns the profile and the live reader.
const Admission = @This();
const std = @import("std");
const Profile = @import("profile.zig");
const Procs = @import("../harness/procs.zig");
const files = @import("../settings/files.zig");
const settings_layers = @import("../settings/layers.zig");
const Level = @import("level.zig").Level;

base: ?Profile = null,
setting: ?Setting = null,

pub fn select(owner: *Admission) ?*const Profile {
    // A request admitted OFF stays OFF even if the switch changes before spawn.
    if (owner.setting) |*live| {
        // One snapshot: the level and the profile of the same swap.
        const now = live.snapshot();
        if (now.level == .off) return null;
        if (now.profile) |profile| return profile;
    }
    return if (owner.base) |*base| base else null;
}

/// The user's `sandbox` and `sandbox_level` settings for the shells: level off is the switch
/// off. Each command reads the settings files again
/// when one changed (time or size), so a `/ymir-sandbox` write or a hand edit holds from the
/// next command. A file that does not read or parse keeps the switch in force, as the
/// runner keeps its settings in force. Must not move after `procs_switch`.
pub const Setting = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    files: files.Files,
    stamps: files.Stamps,
    /// Written only under `mutex` with `@atomicStore`: a native tool reads it with no lock
    /// (`@atomicLoad`), the readers under `mutex` read it plainly.
    level_now: Level,
    /// The shells of the tools and the runner ask from their own threads.
    mutex: std.Io.Mutex = .init,
    /// The profile of the last live reload, under `mutex`; null: `Admission.base`. It does not
    /// change after it is put and lives as long as the setting.
    profile: ?*const Profile = null,

    pub fn procs_switch(setting: *Setting) Procs.SandboxSwitch {
        return .{ .context = setting, .on_fn = on_entry };
    }

    fn on_entry(context: *anyopaque) bool {
        const setting: *Setting = @ptrCast(@alignCast(context));
        return setting.on();
    }

    pub fn on(setting: *Setting) bool {
        return setting.level() != .off;
    }

    /// Puts a settings swap in force as one: the level, the stamps of the files it read and
    /// the profile of a live reload (null: the profile in force stays).
    pub fn publish(setting: *Setting, level_in: Level, profile: ?*const Profile) void {
        const fresh: ?files.Stamps = files.stamps_of(
            setting.io,
            std.Io.Dir.cwd(),
            setting.files,
        ) catch null;
        setting.mutex.lockUncancelable(setting.io);
        defer setting.mutex.unlock(setting.io);
        @atomicStore(Level, &setting.level_now, level_in, .monotonic);
        if (fresh) |stamps| setting.stamps = stamps;
        if (profile) |next| setting.profile = next;
    }

    pub const Snapshot = struct { level: Level, profile: ?*const Profile };

    /// The level and the profile in force, read under one lock.
    pub fn snapshot(setting: *Setting) Snapshot {
        setting.mutex.lockUncancelable(setting.io);
        defer setting.mutex.unlock(setting.io);
        return .{ .level = setting.level_locked(), .profile = setting.profile };
    }

    /// The sandbox level in force; a file that does not read or parse keeps the last one.
    pub fn level(setting: *Setting) Level {
        setting.mutex.lockUncancelable(setting.io);
        defer setting.mutex.unlock(setting.io);
        return setting.level_locked();
    }

    fn level_locked(setting: *Setting) Level {
        const now = files.stamps_of(
            setting.io,
            std.Io.Dir.cwd(),
            setting.files,
        ) catch return setting.level_now;
        if (files.stamps_equal(&now, &setting.stamps)) return setting.level_now;
        var scratch: std.heap.ArenaAllocator = .init(setting.gpa);
        defer scratch.deinit();
        const loaded = files.load(
            scratch.allocator(),
            setting.io,
            std.Io.Dir.cwd(),
            setting.files,
        ) catch return setting.level_now;
        // The stamps of a bad file too: it is read again only after its next change.
        setting.stamps = loaded.stamps;
        if (loaded.bad.len > 0) return setting.level_now;
        const fresh = settings_layers.sandbox_os_level_of(
            scratch.allocator(),
            &loaded.stack,
        ) catch return setting.level_now;
        @atomicStore(Level, &setting.level_now, fresh, .monotonic);
        return fresh;
    }
};
