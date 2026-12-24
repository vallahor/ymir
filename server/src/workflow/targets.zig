//! Dynamic `.zon` target registry for workflow remote execution (`WorkflowHooks.dispatch_remote`).
//!
//! Resolution precedence (fail-closed on malformed `.zon` or unknown targets/transports):
//! 1. Embedded default: empty target list (`DEFAULT_ZON`).
//! 2. User tier:    `<home>/.ymir/targets.zon`
//! 3. Project tier: `<workspace>/.ymir/targets.zon` (overrides user targets with the same `name`).
//!
//! No hostnames, endpoints, or provider credentials are hardcoded in source. Bearer tokens for
//! `.http` targets are referenced strictly by environment variable name (`auth_env`) and resolved
//! fail-closed at dispatch time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const confined_file = @import("../prompts/confined_file.zig");

pub const TARGETS_REL_DIR = ".ymir";
pub const TARGETS_FILE_NAME = "targets.zon";
pub const DEFAULT_ZON = ".{ .targets = .{} }";

pub const NAME_LEN_MAX: usize = 64;
pub const FILE_BYTES_MAX: usize = 64 * 1024;
pub const TARGETS_MAX: usize = 64;
pub const COMMAND_ARGS_MAX: usize = 32;
pub const LABELS_MAX: usize = 16;
pub const TAGS_MAX: usize = 16;
pub const DEFAULT_TIMEOUT_MS: u64 = 5 * 60 * 1000;
pub const TIMEOUT_MS_MAX: u64 = 60 * 60 * 1000;

/// Closed set of execution transports supported by `.ymir/targets.zon`.
pub const TransportKind = enum {
    local,
    ssh,
    http,
    unix,

    pub fn parse(text: []const u8) error{UnknownTransportKind}!TransportKind {
        return std.meta.stringToEnum(TransportKind, text) orelse error.UnknownTransportKind;
    }
};

/// One execution target configured in `targets.zon`.
pub const Target = struct {
    name: []const u8,
    kind: TransportKind,
    host: []const u8 = "",
    url: []const u8 = "",
    socket: []const u8 = "",
    user: []const u8 = "",
    port: ?u16 = null,
    workdir: []const u8 = "",
    command: []const []const u8 = &.{},
    auth_env: []const u8 = "",
    timeout_ms: u64 = DEFAULT_TIMEOUT_MS,
    labels: []const []const u8 = &.{},
    tags: []const []const u8 = &.{},
};

/// Closed-world `.zon` root schema for `targets.zon`.
pub const TargetsFile = struct {
    targets: []const Target = &.{},
};

/// Merged registry of targets across default, user, and project tiers.
pub const Registry = struct {
    targets: []const Target = &.{},

    pub fn find(self: Registry, name: []const u8) ?Target {
        for (self.targets) |t| {
            if (std.mem.eql(u8, t.name, name)) return t;
        }
        return null;
    }
};

pub const LoadResult = union(enum) {
    ok: Registry,
    refused: []const u8,
};

pub const LookupResult = union(enum) {
    ok: Target,
    refused: []const u8,
};

pub const AuthResult = union(enum) {
    ok: []const u8,
    refused: []const u8,
};

const TierLoad = union(enum) {
    not_found,
    ok: TargetsFile,
    refused: []const u8,
};

/// Validates a target identifier (`[A-Za-z0-9][A-Za-z0-9_.-]*`, up to `NAME_LEN_MAX` bytes).
pub fn is_valid_name(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_LEN_MAX) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    }
    return true;
}

/// Validates an environment variable identifier (`[A-Za-z_][A-Za-z0-9_]*`).
/// Rejects inline tokens, whitespace, and `KEY=VAL` strings.
pub fn is_valid_env_name(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

fn has_control_or_space(s: []const u8) bool {
    for (s) |c| {
        if (c <= 0x20 or c == 0x7f) return true;
    }
    return false;
}

fn has_control(s: []const u8) bool {
    for (s) |c| {
        if (c < 0x20 or c == 0x7f) return true;
    }
    return false;
}

fn validate_target(arena: Allocator, t: Target, label: []const u8) Allocator.Error!?[]const u8 {
    if (!is_valid_name(t.name)) {
        return try std.fmt.allocPrint(
            arena,
            "targets ({s}): invalid target name \"{s}\"",
            .{ label, t.name },
        );
    }
    if (t.timeout_ms == 0 or t.timeout_ms > TIMEOUT_MS_MAX) {
        return try std.fmt.allocPrint(
            arena,
            "targets ({s}): target \"{s}\" timeout_ms must be in 1..{d}",
            .{ label, t.name, TIMEOUT_MS_MAX },
        );
    }
    if (t.command.len > COMMAND_ARGS_MAX) {
        return try std.fmt.allocPrint(
            arena,
            "targets ({s}): target \"{s}\" exceeds {d} command arguments",
            .{ label, t.name, COMMAND_ARGS_MAX },
        );
    }
    for (t.command) |arg| {
        if (arg.len == 0) {
            return try std.fmt.allocPrint(
                arena,
                "targets ({s}): target \"{s}\" command arguments must be non-empty",
                .{ label, t.name },
            );
        }
    }
    if (t.labels.len > LABELS_MAX) {
        return try std.fmt.allocPrint(
            arena,
            "targets ({s}): target \"{s}\" exceeds {d} labels",
            .{ label, t.name, LABELS_MAX },
        );
    }
    for (t.labels) |lbl| {
        if (std.mem.trim(u8, lbl, " \t\r\n").len == 0) {
            return try std.fmt.allocPrint(
                arena,
                "targets ({s}): target \"{s}\" labels must be non-empty",
                .{ label, t.name },
            );
        }
    }
    if (t.tags.len > TAGS_MAX) {
        return try std.fmt.allocPrint(
            arena,
            "targets ({s}): target \"{s}\" exceeds {d} tags",
            .{ label, t.name, TAGS_MAX },
        );
    }
    for (t.tags) |tag| {
        if (std.mem.trim(u8, tag, " \t\r\n").len == 0) {
            return try std.fmt.allocPrint(
                arena,
                "targets ({s}): target \"{s}\" tags must be non-empty",
                .{ label, t.name },
            );
        }
    }
    if (t.auth_env.len > 0 and !is_valid_env_name(t.auth_env)) {
        return try std.fmt.allocPrint(
            arena,
            "targets ({s}): target \"{s}\" auth_env must be an environment variable name",
            .{ label, t.name },
        );
    }
    if (t.workdir.len > 0 and has_control(t.workdir)) {
        return try std.fmt.allocPrint(
            arena,
            "targets ({s}): target \"{s}\" workdir contains control characters",
            .{ label, t.name },
        );
    }

    switch (t.kind) {
        .local => {
            if (t.command.len == 0) {
                return try std.fmt.allocPrint(
                    arena,
                    "targets ({s}): local target \"{s}\" requires a non-empty command",
                    .{ label, t.name },
                );
            }
        },
        .ssh => {
            if (t.host.len == 0 or t.host[0] == '-' or has_control_or_space(t.host)) {
                return try std.fmt.allocPrint(
                    arena,
                    "targets ({s}): ssh target \"{s}\" requires a valid host",
                    .{ label, t.name },
                );
            }
            if (t.user.len > 0 and (t.user[0] == '-' or has_control_or_space(t.user))) {
                return try std.fmt.allocPrint(
                    arena,
                    "targets ({s}): ssh target \"{s}\" has invalid user",
                    .{ label, t.name },
                );
            }
            if (t.port) |p| {
                if (p == 0) {
                    return try std.fmt.allocPrint(
                        arena,
                        "targets ({s}): ssh target \"{s}\" port must be > 0",
                        .{ label, t.name },
                    );
                }
            }
        },
        .http => {
            const rest = std.mem.cutPrefix(u8, t.url, "https://") orelse
                std.mem.cutPrefix(u8, t.url, "http://") orelse "";
            if (rest.len == 0 or has_control_or_space(t.url)) {
                return try std.fmt.allocPrint(
                    arena,
                    "targets ({s}): http target \"{s}\" requires a valid http:// or https:// url",
                    .{ label, t.name },
                );
            }
        },
        .unix => {
            if (t.socket.len == 0 or has_control(t.socket)) {
                return try std.fmt.allocPrint(
                    arena,
                    "targets ({s}): unix target \"{s}\" requires a valid socket path",
                    .{ label, t.name },
                );
            }
        },
    }
    return null;
}

/// Parses and validates a `.zon` targets file strictly (`ignore_unknown_fields = false`).
pub fn parse_targets_zon(
    arena: Allocator,
    src: []const u8,
    label: []const u8,
) Allocator.Error!LoadResult {
    if (src.len > FILE_BYTES_MAX) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "targets ({s}): exceeds {d} byte limit",
            .{ label, FILE_BYTES_MAX },
        ) };
    }
    if (std.mem.findScalar(u8, src, 0) != null) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "targets ({s}): contains NUL byte",
            .{label},
        ) };
    }
    const zsrc = try arena.dupeSentinel(u8, src, 0);
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(TargetsFile, .{
        .gpa = arena,
        .arena = arena,
        .source = zsrc,
        .diagnostics = &diag,
        .ignore_unknown_fields = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            const detail = try std.fmt.allocPrint(arena, "{f}", .{diag.fmt(label)});
            return .{ .refused = try std.fmt.allocPrint(
                arena,
                "targets ({s}): invalid .zon: {s}",
                .{ label, std.mem.trim(u8, detail, " \t\r\n") },
            ) };
        },
    };
    if (parsed.targets.len > TARGETS_MAX) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "targets ({s}): at most {d} targets allowed",
            .{ label, TARGETS_MAX },
        ) };
    }
    for (parsed.targets, 0..) |t, i| {
        if (try validate_target(arena, t, label)) |why| {
            return .{ .refused = why };
        }
        for (parsed.targets[0..i]) |prev| {
            if (std.mem.eql(u8, prev.name, t.name)) {
                return .{ .refused = try std.fmt.allocPrint(
                    arena,
                    "targets ({s}): duplicate target name \"{s}\"",
                    .{ label, t.name },
                ) };
            }
        }
    }
    return .{ .ok = .{ .targets = parsed.targets } };
}

fn load_tier(
    arena: Allocator,
    io: Io,
    root: []const u8,
    label: []const u8,
) Allocator.Error!TierLoad {
    if (root.len == 0) return .not_found;
    return switch (try confined_file.read(arena, io, .{
        .root = root,
        .rel_dir = TARGETS_REL_DIR,
        .file_name = TARGETS_FILE_NAME,
        .label = label,
        .bytes_max = FILE_BYTES_MAX,
    })) {
        .ok => |bytes| switch (try parse_targets_zon(arena, bytes, label)) {
            .ok => |reg| .{ .ok = .{ .targets = reg.targets } },
            .refused => |why| .{ .refused = why },
        },
        .not_found => .not_found,
        .refused => |why| .{ .refused = why },
    };
}

/// Loads and merges targets from:
/// 1. Embedded `DEFAULT_ZON` (empty default)
/// 2. `<home>/.ymir/targets.zon` (user tier)
/// 3. `<project_root>/.ymir/targets.zon` (project tier; overrides user targets by `name`)
pub fn load_registry(
    arena: Allocator,
    io: Io,
    project_root: []const u8,
    home: []const u8,
) Allocator.Error!LoadResult {
    var merged: std.ArrayList(Target) = .empty;

    switch (try parse_targets_zon(arena, DEFAULT_ZON, "default")) {
        .ok => |reg| {
            for (reg.targets) |t| try merged.append(arena, t);
        },
        .refused => |why| return .{ .refused = why },
    }

    switch (try load_tier(arena, io, home, "user ~/.ymir/targets.zon")) {
        .not_found => {},
        .refused => |why| return .{ .refused = why },
        .ok => |user_file| {
            for (user_file.targets) |t| {
                try upsert_target(arena, &merged, t);
            }
        },
    }

    switch (try load_tier(arena, io, project_root, "project .ymir/targets.zon")) {
        .not_found => {},
        .refused => |why| return .{ .refused = why },
        .ok => |proj_file| {
            for (proj_file.targets) |t| {
                try upsert_target(arena, &merged, t);
            }
        },
    }

    if (merged.items.len > TARGETS_MAX) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "targets: merged registry exceeds {d} targets",
            .{TARGETS_MAX},
        ) };
    }
    return .{ .ok = .{ .targets = merged.items } };
}

fn upsert_target(
    arena: Allocator,
    list: *std.ArrayList(Target),
    target: Target,
) Allocator.Error!void {
    for (list.items) |*existing| {
        if (std.mem.eql(u8, existing.name, target.name)) {
            existing.* = target;
            return;
        }
    }
    try list.append(arena, target);
}

/// Looks up a single target by `name` across the layered `.zon` registry (fail-closed).
pub fn lookup(
    arena: Allocator,
    io: Io,
    project_root: []const u8,
    home: []const u8,
    name: []const u8,
) Allocator.Error!LookupResult {
    if (!is_valid_name(name)) {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "remote target \"{s}\" is not a valid target name",
            .{name},
        ) };
    }
    const reg = switch (try load_registry(arena, io, project_root, home)) {
        .ok => |r| r,
        .refused => |why| return .{ .refused = why },
    };
    const found = reg.find(name) orelse {
        return .{ .refused = try std.fmt.allocPrint(
            arena,
            "remote target \"{s}\" not found in .ymir/targets.zon or ~/.ymir/targets.zon",
            .{name},
        ) };
    };
    return .{ .ok = found };
}

/// Resolves `target.auth_env` from `env` (`KEY=VALUE` entries).
/// Returns `.{ .ok = "" }` when `auth_env` is unset; fails closed when `auth_env` is set
/// but missing or empty in `env`.
pub fn resolve_auth_token(
    arena: Allocator,
    target: Target,
    env: []const []const u8,
) Allocator.Error!AuthResult {
    if (target.auth_env.len == 0) return .{ .ok = "" };
    for (env) |entry| {
        const eq = std.mem.findScalar(u8, entry, '=') orelse continue;
        if (std.mem.eql(u8, entry[0..eq], target.auth_env)) {
            const val = entry[eq + 1 ..];
            if (val.len == 0) {
                return .{ .refused = try std.fmt.allocPrint(
                    arena,
                    "remote target \"{s}\": auth_env \"{s}\" is empty",
                    .{ target.name, target.auth_env },
                ) };
            }
            return .{ .ok = val };
        }
    }
    return .{ .refused = try std.fmt.allocPrint(
        arena,
        "remote target \"{s}\": auth_env \"{s}\" is not set",
        .{ target.name, target.auth_env },
    ) };
}
