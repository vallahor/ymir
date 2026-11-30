//! The sandbox level: one slider from no lock at all (`off`, 0) through the floor steps to
//! `locked`. The settings key `sandbox_level` holds its word; inside the server it is `Level`.
//! The user's ruling (2026-11-29) is in docs/lessons/decisions/, the "sandbox levels" lesson:
//! off removes every lock, the floor too; the steps left of `open` remove the floor locks one
//! by one; `standard` is the default and equals the behavior before levels.

const std = @import("std");

/// The levels, from the least to the most restrictive: the order is the slider.
pub const Level = enum(u8) {
    off,
    floor_state,
    floor_secrets,
    floor_startup,
    open,
    standard,
    guarded,
    locked,

    pub const default: Level = .standard;

    /// The level of a settings word; null: an unknown word.
    pub fn parse(word: []const u8) ?Level {
        return std.meta.stringToEnum(Level, word);
    }

    /// The settings word of the level.
    pub fn text(level: Level) []const u8 {
        return @tagName(level);
    }

    /// The place on the slider: a higher rank is stricter.
    pub fn rank(level: Level) u8 {
        return @backingInt(level);
    }

    /// The floor locks the level keeps.
    pub fn floor(level: Level) FloorLocks {
        return switch (level) {
            .off => .empty,
            .floor_state => .initOne(.ymir_state),
            .floor_secrets => .initMany(&.{ .ymir_state, .secrets }),
            .floor_startup => .initMany(&.{ .ymir_state, .secrets, .startup }),
            .open, .standard, .guarded, .locked => .full,
        };
    }

    /// What the OS sandbox of the shells gives at the level.
    pub fn shape(level: Level) Shape {
        return switch (level) {
            .off => .{ .os = false, .writes = .anywhere, .net = .open },
            .floor_state, .floor_secrets, .floor_startup, .open => .{
                .os = true,
                .writes = .anywhere,
                .net = .open,
            },
            .standard => .{ .os = true, .writes = .standard, .net = .setting },
            .guarded => .{
                .os = true,
                .writes = .project,
                .net = .allowlist_most,
                .caches = false,
                .env = .allowlist,
            },
            .locked => .{
                .os = true,
                .writes = .scratch,
                .net = .closed,
                .caches = false,
                .env = .allowlist,
            },
        };
    }
};

/// The settings words of the levels, in slider order (`settings/table.zig`).
pub const WORDS = [_][]const u8{
    "off",  "floor_state", "floor_secrets", "floor_startup",
    "open", "standard",    "guarded",       "locked",
};

comptime {
    @setEvalBranchQuota(10_000);
    for (WORDS, 0..) |word, index| {
        std.debug.assert(@backingInt(Level.parse(word).?) == index);
    }
    std.debug.assert(WORDS.len == std.meta.tags(Level).len);
}

/// The groups of the floor, in the order the slider takes them away (the last first).
pub const FloorLock = enum {
    /// ymir's own state: its databases, settings and policy files; the agent does not stop
    /// ymir itself.
    ymir_state,
    /// Credentials, the keychain and the ssh agent.
    secrets,
    /// Login and startup files: they run code at the user's next login.
    startup,
    /// Commands that act as another user or erase devices (sudo, dd, mkfs).
    commands,
};

pub const FloorLocks = std.EnumSet(FloorLock);

/// Where the shells may write.
pub const Writes = enum {
    /// Everywhere the user can write, but the floor.
    anywhere,
    /// The project, the git folders, the scratch and temp folders and the tool caches.
    standard,
    /// The project, the git folders, the scratch and temp folders.
    project,
    /// The scratch and temp folders only: the project is read-only.
    scratch,
};

/// The network of the shells.
pub const NetCap = enum {
    /// Open, whatever `sandbox_net` says.
    open,
    /// As `sandbox_net` says.
    setting,
    /// As `sandbox_net` says, but at most the allowlist.
    allowlist_most,
    /// Closed, whatever `sandbox_net` says.
    closed,
};

/// The environment of the shells.
pub const Env = enum { whole, allowlist };

pub const Shape = struct {
    /// The OS sandbox wraps the shells.
    os: bool,
    writes: Writes,
    net: NetCap,
    /// The tool caches of the home are writable.
    caches: bool = true,
    env: Env = .whole,
};

/// The environment keys the shells keep at `Env.allowlist`.
pub const ENV_ALLOW = [_][]const u8{ "PATH", "HOME", "LANG", "TERM", "TMPDIR", "USER", "SHELL" };

pub const SettingError = error{UnknownLevel};

/// The level of the merged `sandbox_level` setting (its JSON text; null: the default). A word
/// outside the levels is an error: the settings check refuses it where it enters, so it is
/// never kept as a level.
pub fn from_settings(level_json: ?[]const u8) SettingError!Level {
    const json = level_json orelse return Level.default;
    const quoted = json.len >= 2 and json[0] == '"' and json[json.len - 1] == '"';
    if (!quoted) return error.UnknownLevel;
    return Level.parse(json[1 .. json.len - 1]) orelse error.UnknownLevel;
}

/// The level the OS sandbox of the shells takes: `off` when the `sandbox` switch (its JSON
/// text) is "off". The switch turns off the OS sandbox only: the floor locks stay with `level`.
pub fn of_switch(level: Level, sandbox_json: ?[]const u8) Level {
    const json = sandbox_json orelse return level;
    const quoted = json.len >= 2 and json[0] == '"' and json[json.len - 1] == '"';
    const word = if (quoted) json[1 .. json.len - 1] else "";
    // As `guard.sandbox_on`: only "off" turns it off; another value keeps the sandbox.
    return switch (std.meta.stringToEnum(enum { on, off }, word) orelse .on) {
        .on => level,
        .off => .off,
    };
}

const testing = std.testing;

// no reference test: `git grep -n -i "sandbox_level\|floor_state" a0301b53d` finds nothing; the
// expected rows are the level table of the design (yw_51781fd2610c5531/design.md, 4.1 and 4.2)
// with the user's slider ruling.
test "sandbox level: off keeps no floor lock and no OS sandbox" {
    try testing.expect(Level.off.floor().eql(.empty));
    try testing.expect(!Level.off.shape().os);
    try testing.expectEqual(Writes.anywhere, Level.off.shape().writes);
    try testing.expectEqual(NetCap.open, Level.off.shape().net);
}

// no reference test: git grep -i 'sandbox_level\|guarded\|locked' a0301b53d
// -- '*_test.odin' finds no sandbox level.
test "sandbox level: the floor steps add the floor locks one by one" {
    try testing.expect(Level.floor_state.floor().eql(.initOne(.ymir_state)));
    try testing.expect(Level.floor_secrets.floor().eql(.initMany(&.{ .ymir_state, .secrets })));
    try testing.expect(Level.floor_startup.floor().eql(.initMany(&.{
        .ymir_state, .secrets, .startup,
    })));
    for ([_]Level{ .floor_state, .floor_secrets, .floor_startup }) |level| {
        try testing.expect(!level.floor().contains(.commands));
        try testing.expect(level.shape().os);
        try testing.expectEqual(Writes.anywhere, level.shape().writes);
        try testing.expectEqual(NetCap.open, level.shape().net);
    }
}

// no reference test: git grep -i 'sandbox_level\|guarded\|locked' a0301b53d
// -- '*_test.odin' finds no sandbox level.
test "sandbox level: open keeps the whole floor, writes anywhere and opens the network" {
    try testing.expect(Level.open.floor().eql(.full));
    try testing.expectEqual(
        Shape{ .os = true, .writes = .anywhere, .net = .open },
        Level.open.shape(),
    );
}

// no reference test: git grep -i 'sandbox_level\|guarded\|locked' a0301b53d
// -- '*_test.odin' finds no sandbox level.
test "sandbox level: standard is the default and the sandbox as before levels" {
    try testing.expectEqual(Level.standard, Level.default);
    try testing.expect(Level.standard.floor().eql(.full));
    try testing.expectEqual(
        Shape{ .os = true, .writes = .standard, .net = .setting },
        Level.standard.shape(),
    );
    try testing.expectEqual(Level.standard, try from_settings(null));
    try testing.expectEqual(Level.standard, of_switch(try from_settings(null), "\"on\""));
}

// no reference test: git grep -i 'sandbox_level\|guarded\|locked' a0301b53d
// -- '*_test.odin' finds no sandbox level.
test "sandbox level: guarded writes in the project, no caches, allowlist at most, short env" {
    try testing.expect(Level.guarded.floor().eql(.full));
    try testing.expectEqual(Shape{
        .os = true,
        .writes = .project,
        .net = .allowlist_most,
        .caches = false,
        .env = .allowlist,
    }, Level.guarded.shape());
}

// no reference test: git grep -i 'sandbox_level\|guarded\|locked' a0301b53d
// -- '*_test.odin' finds no sandbox level.
test "sandbox level: locked writes in the scratch folder only and closes the network" {
    try testing.expect(Level.locked.floor().eql(.full));
    try testing.expectEqual(Shape{
        .os = true,
        .writes = .scratch,
        .net = .closed,
        .caches = false,
        .env = .allowlist,
    }, Level.locked.shape());
}

// no reference test: git grep -i 'sandbox_level\|guarded\|locked' a0301b53d
// -- '*_test.odin' finds no sandbox level.
test "sandbox level: words, order, the sandbox switch, an unknown word is an error" {
    for (WORDS, 0..) |word, index| {
        const level = Level.parse(word).?;
        try testing.expectEqualStrings(word, level.text());
        try testing.expectEqual(index, level.rank());
    }
    try testing.expect(Level.parse("turbo") == null);
    try testing.expect(Level.guarded.rank() > Level.standard.rank());
    // The switch off turns off the OS sandbox; the level itself (the floor) is unchanged.
    try testing.expectEqual(Level.off, of_switch(.locked, "\"off\""));
    try testing.expectEqual(Level.guarded, of_switch(.guarded, "\"on\""));
    try testing.expectEqual(Level.off, try from_settings("\"off\""));
    try testing.expectError(error.UnknownLevel, from_settings("\"turbo\""));
    try testing.expectError(error.UnknownLevel, from_settings("3"));
}
