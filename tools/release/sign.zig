//! Typed cross-OS code signing and notarization plans for macOS, Windows, and Linux releases.
//! Pure command builders live here so macOS codesign/notarytool and Windows signtool invocations
//! are unit-tested on every host OS.

const std = @import("std");
const Allocator = std.mem.Allocator;
const plan = @import("plan.zig");

pub const DEFAULT_WINDOWS_TIMESTAMP_URL = "http://timestamp.digicert.com";
pub const MACOS_SERVER_ENTITLEMENTS = "packaging/macos/server.entitlements";
pub const MACOS_GUI_ENTITLEMENTS = "packaging/macos/gui.entitlements";

/// Whether a macOS signing identity is ad-hoc (`-`) or a real certificate (Apple Development /
/// Developer ID Application).
pub const MacosMode = enum {
    ad_hoc,
    developer_identity,
};

/// Role of a macOS artifact for Hardened Runtime entitlements selection.
pub const MacosTarget = enum {
    server,
    gui,
    library,
    app_bundle,
};

pub const MacosConfig = struct {
    identity: []const u8,
    notarize_profile: ?[]const u8 = null,
};

pub const WindowsConfig = struct {
    thumbprint: []const u8,
    timestamp_url: []const u8 = DEFAULT_WINDOWS_TIMESTAMP_URL,
};

/// Active signing strategy for a single release target.
pub const Signing = union(enum) {
    none,
    macos: MacosConfig,
    windows: WindowsConfig,
};

pub const Inputs = struct {
    macos_identity: ?[]const u8 = null,
    macos_notarize_profile: ?[]const u8 = null,
    windows_thumbprint: ?[]const u8 = null,
    windows_timestamp_url: []const u8 = DEFAULT_WINDOWS_TIMESTAMP_URL,
};

pub fn macos_mode(identity: []const u8) MacosMode {
    if (std.mem.eql(u8, identity, "-")) return .ad_hoc;
    return .developer_identity;
}

pub fn entitlements_path(target: MacosTarget) ?[]const u8 {
    return switch (target) {
        .server => MACOS_SERVER_ENTITLEMENTS,
        .gui, .app_bundle => MACOS_GUI_ENTITLEMENTS,
        .library => null,
    };
}

/// Selects the signing strategy for `os` from CLI inputs. Linux releases verify via SHA256SUMS.
pub fn for_system(os: plan.Os, inputs: Inputs) Signing {
    return switch (os) {
        .macos => if (inputs.macos_identity) |identity|
            .{ .macos = .{
                .identity = identity,
                .notarize_profile = inputs.macos_notarize_profile,
            } }
        else
            .none,
        .windows => if (inputs.windows_thumbprint) |thumbprint|
            .{ .windows = .{
                .thumbprint = thumbprint,
                .timestamp_url = inputs.windows_timestamp_url,
            } }
        else
            .none,
        .linux => .none,
    };
}

/// Maps a release file path (`dest`) to its macOS signing target, or null when not a Mach-O binary.
pub fn macos_target_for_dest(dest: []const u8) ?MacosTarget {
    const base = std.fs.path.basename(dest);
    if (std.mem.eql(u8, base, "ymir-server")) return .server;
    if (std.mem.eql(u8, base, "ymir-gui")) return .gui;
    if (std.mem.eql(u8, base, "ymir") or std.mem.eql(u8, base, "ymir-tui")) return .library;
    if (std.mem.endsWith(u8, base, ".dylib")) return .library;
    return null;
}

/// Returns true when a release file path (`dest`) is a Windows PE image signed by Authenticode.
pub fn is_windows_signable(dest: []const u8) bool {
    const base = std.fs.path.basename(dest);
    return std.mem.endsWith(u8, base, ".exe") or std.mem.endsWith(u8, base, ".dll");
}

/// Validates a 40-hex-character SHA-1 Authenticode certificate thumbprint.
pub fn valid_thumbprint(text: []const u8) bool {
    if (text.len != 40) return false;
    for (text) |byte| {
        if (!std.ascii.isHex(byte)) return false;
    }
    return true;
}

/// Validates a timestamp server URL (`http://` or `https://`).
pub fn valid_timestamp_url(url: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, url, "https://") orelse
        std.mem.cutPrefix(u8, url, "http://") orelse return false;
    return rest.len > 0;
}

/// Builds the `/usr/bin/codesign` argv for one macOS binary or `.app` bundle.
pub fn macos_codesign_argv(
    arena: Allocator,
    identity: []const u8,
    target: MacosTarget,
    artifact_path: []const u8,
) Allocator.Error![]const []const u8 {
    std.debug.assert(identity.len > 0);
    std.debug.assert(artifact_path.len > 0);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "/usr/bin/codesign", "--force", "--sign", identity });
    switch (macos_mode(identity)) {
        .ad_hoc => {},
        .developer_identity => try argv.appendSlice(arena, &.{
            "--options",
            "runtime",
            "--timestamp",
        }),
    }
    if (entitlements_path(target)) |entitlements| {
        try argv.appendSlice(arena, &.{ "--entitlements", entitlements });
    }
    try argv.append(arena, artifact_path);
    return argv.items;
}

/// Builds the `/usr/bin/xcrun notarytool submit` argv for a macOS release archive.
pub fn macos_notarize_argv(
    arena: Allocator,
    archive_path: []const u8,
    profile: []const u8,
) Allocator.Error![]const []const u8 {
    std.debug.assert(archive_path.len > 0);
    std.debug.assert(profile.len > 0);
    const argv = try arena.alloc([]const u8, 7);
    argv[0] = "/usr/bin/xcrun";
    argv[1] = "notarytool";
    argv[2] = "submit";
    argv[3] = archive_path;
    argv[4] = "--keychain-profile";
    argv[5] = profile;
    argv[6] = "--wait";
    return argv;
}

/// Builds the `signtool.exe sign` argv for one Windows `.exe` or `.dll`.
pub fn windows_signtool_argv(
    arena: Allocator,
    config: WindowsConfig,
    artifact_path: []const u8,
) Allocator.Error![]const []const u8 {
    std.debug.assert(config.thumbprint.len > 0);
    std.debug.assert(artifact_path.len > 0);
    const argv = try arena.alloc([]const u8, 11);
    argv[0] = "signtool.exe";
    argv[1] = "sign";
    argv[2] = "/fd";
    argv[3] = "SHA256";
    argv[4] = "/tr";
    argv[5] = config.timestamp_url;
    argv[6] = "/td";
    argv[7] = "SHA256";
    argv[8] = "/sha1";
    argv[9] = config.thumbprint;
    argv[10] = artifact_path;
    return argv;
}

const testing = std.testing;

test "sign: macOS codesign argv applies hardened runtime and entitlements by target" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dev_server = try macos_codesign_argv(
        arena,
        "Developer ID Application: Example (TEAM123456)",
        .server,
        "out/ymir-server",
    );
    try testing.expectEqualSlices([]const u8, &.{
        "/usr/bin/codesign",
        "--force",
        "--sign",
        "Developer ID Application: Example (TEAM123456)",
        "--options",
        "runtime",
        "--timestamp",
        "--entitlements",
        MACOS_SERVER_ENTITLEMENTS,
        "out/ymir-server",
    }, dev_server);

    const ad_hoc_lib = try macos_codesign_argv(arena, "-", .library, "out/libfff_c.dylib");
    try testing.expectEqualSlices([]const u8, &.{
        "/usr/bin/codesign",
        "--force",
        "--sign",
        "-",
        "out/libfff_c.dylib",
    }, ad_hoc_lib);

    const notarize = try macos_notarize_argv(arena, "out/ymir.zip", "ymir-notary");
    try testing.expectEqualSlices([]const u8, &.{
        "/usr/bin/xcrun",
        "notarytool",
        "submit",
        "out/ymir.zip",
        "--keychain-profile",
        "ymir-notary",
        "--wait",
    }, notarize);
}

test "sign: Windows signtool argv and per-OS strategy selection" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const thumb = "0123456789abcdef0123456789abcdef01234567";
    try testing.expect(valid_thumbprint(thumb));
    try testing.expect(!valid_thumbprint("short"));
    try testing.expect(!valid_thumbprint("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"));
    try testing.expect(valid_timestamp_url("https://timestamp.digicert.com"));
    try testing.expect(!valid_timestamp_url("ftp://example.com"));

    const inputs: Inputs = .{
        .macos_identity = "Developer ID Application: Example",
        .windows_thumbprint = thumb,
    };
    try testing.expect(for_system(.macos, inputs) == .macos);
    try testing.expect(for_system(.windows, inputs) == .windows);
    try testing.expect(for_system(.linux, inputs) == .none);

    const win_argv = try windows_signtool_argv(arena, for_system(.windows, inputs).windows, "out/ymir-server.exe");
    try testing.expectEqualSlices([]const u8, &.{
        "signtool.exe",
        "sign",
        "/fd",
        "SHA256",
        "/tr",
        DEFAULT_WINDOWS_TIMESTAMP_URL,
        "/td",
        "SHA256",
        "/sha1",
        thumb,
        "out/ymir-server.exe",
    }, win_argv);

    try testing.expect(is_windows_signable("ymir-server.exe"));
    try testing.expect(is_windows_signable("libfff_c.dll"));
    try testing.expect(!is_windows_signable("licenses/LICENSE.md"));
    try testing.expectEqual(MacosTarget.server, macos_target_for_dest("ymir-server").?);
    try testing.expectEqual(MacosTarget.gui, macos_target_for_dest("ymir-gui").?);
    try testing.expectEqual(MacosTarget.library, macos_target_for_dest("libfff_c.dylib").?);
    try testing.expectEqual(@as(?MacosTarget, null), macos_target_for_dest("README.md"));
}
