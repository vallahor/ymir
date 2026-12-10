//! Release plan for ymir-gui (standalone desktop client zip; requires ymir installed).
//! Pure functions and data: no file system, no processes, and no network.
//!
//! Each release folder is `ymir-gui-VERSION-OS-ARCH` with `ymir-gui` (or `ymir-gui.exe` on
//! Windows), `LICENSE`, `licenses/`, and `SHA256SUMS`.
const std = @import("std");

pub const Os = enum { macos, linux, windows };
pub const Arch = enum { aarch64, x86_64 };

pub const System = struct {
    os: Os,
    arch: Arch,

    pub fn zig_target(system: System) []const u8 {
        return switch (system.os) {
            .macos => switch (system.arch) {
                .aarch64 => "aarch64-macos",
                .x86_64 => "x86_64-macos",
            },
            .linux => switch (system.arch) {
                .aarch64 => "aarch64-linux-gnu.2.29",
                .x86_64 => "x86_64-linux-gnu.2.29",
            },
            .windows => switch (system.arch) {
                .aarch64 => "aarch64-windows",
                .x86_64 => "x86_64-windows",
            },
        };
    }
};

pub const Release = struct {
    system: System,

    pub fn name(
        release: Release,
        arena: std.mem.Allocator,
        version: []const u8,
    ) std.mem.Allocator.Error![]u8 {
        return arena.print("ymir-gui-{s}-{t}-{t}", .{
            version,
            release.system.os,
            release.system.arch,
        });
    }

    pub fn exe_suffix(release: Release) []const u8 {
        return if (release.system.os == .windows) ".exe" else "";
    }
};

pub const Source = union(enum) {
    built_gui,
    repo: []const u8,
    package: struct { name: []const u8, file: []const u8 },
};

pub const File = struct {
    dest: []const u8,
    source: Source,
};

pub const Licence = struct {
    name: []const u8,
    package: ?[]const u8 = null,
    file: ?[]const u8 = null,
    repo: ?[]const u8 = null,
    windows_only: bool = false,

    pub fn shipped(licence: Licence, release: Release) bool {
        if (licence.windows_only) return release.system.os == .windows;
        return true;
    }

    pub fn dest(licence: Licence, arena: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const path = licence.file orelse licence.repo orelse unreachable;
        const ext = std.fs.path.extension(path);
        return arena.print("licenses/{s}-LICENSE{s}", .{ licence.name, ext });
    }

    pub fn source(licence: Licence) Source {
        if (licence.repo) |path| return .{ .repo = path };
        return .{ .package = .{ .name = licence.package.?, .file = licence.file.? } };
    }
};

pub const THEMES = [_][]const u8{
    "catppuccin-palette",         "rose-pine-neovim", "nord",
    "dracula-visual-studio-code", "kanagawa-nvim",    "everforest",
    "onedark-vim",                "solarized",        "github-nvim-theme",
    "tokyonight-nvim",            "gruvbox",          "alduin",
    "asciinema",                  "aurora",           "ayu",
    "fahrenheit",                 "flexoki",          "harper",
    "hybrid",                     "jellybeans",       "macos-classic",
    "mellifluous",                "molokai",          "spaceduck",
    "twilight",
};

fn theme_licences() [THEMES.len]Licence {
    var result: [THEMES.len]Licence = undefined;
    for (THEMES, &result) |theme, *licence| {
        licence.* = .{ .name = theme, .repo = "licenses/" ++ theme ++ "-LICENSE" };
    }
    return result;
}

pub const LICENSES = [_]Licence{
    .{ .name = "clay", .package = "clay", .file = "LICENSE.md" },
    .{ .name = "SDL", .package = "sdl", .file = "LICENSE.txt" },
    .{ .name = "stb_truetype", .package = "stb", .file = "LICENSE" },
    .{ .name = "stb_image", .repo = "ui/app/vendor/stb/LICENSE" },
    .{ .name = "SourceSans3", .package = "font_sans", .repo = "ui/gui/fonts/SourceSans3-LICENSE.md" },
    .{ .name = "SourceCodePro", .package = "font_mono", .repo = "ui/gui/fonts/SourceCodePro-LICENSE.md" },
    .{ .name = "lucide", .repo = "ui/gui/icons/LICENSE" },
    .{ .name = "JetBrains-icons", .repo = "ui/gui/icons/LICENSE-jetbrains-icons" },
    .{ .name = "octicons", .repo = "ui/gui/icons/LICENSE-octicons" },
    .{ .name = "sherpa-onnx", .repo = "ui/gui/sherpa/LICENSE" },
    .{ .name = "zig", .repo = "licenses/zig-LICENSE", .windows_only = true },
    .{ .name = "wuffs", .package = "ghostty/wuffs/wuffs", .file = "LICENSE-MIT", .windows_only = true },
} ++ theme_licences();

pub fn files(arena: std.mem.Allocator, release: Release) std.mem.Allocator.Error![]File {
    var list: std.ArrayList(File) = .empty;
    const exe = release.exe_suffix();
    try list.append(arena, .{
        .dest = try arena.print("ymir-gui{s}", .{exe}),
        .source = .built_gui,
    });
    try list.append(arena, .{ .dest = "LICENSE", .source = .{ .repo = "LICENSE" } });
    for (LICENSES) |licence| {
        if (!licence.shipped(release)) continue;
        try list.append(arena, .{ .dest = try licence.dest(arena), .source = licence.source() });
    }
    return list.items;
}

const testing = std.testing;

test "gui release plan: macOS ships ymir-gui, LICENSE, and GUI licences without Windows-only files" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const release: Release = .{ .system = .{ .os = .macos, .arch = .aarch64 } };
    try testing.expectEqualStrings(
        "ymir-gui-2026.w50.d4.a1-nightly-macos-aarch64",
        try release.name(arena, "2026.w50.d4.a1-nightly"),
    );
    const list = try files(arena, release);
    try testing.expectEqualStrings("ymir-gui", list[0].dest);
    try testing.expectEqualStrings("LICENSE", list[1].dest);
    var names: std.ArrayList([]const u8) = .empty;
    for (list) |file| try names.append(arena, file.dest);
    const all = try std.mem.join(arena, "\n", names.items);
    try testing.expect(std.mem.find(u8, all, "licenses/SDL-LICENSE.txt") != null);
    try testing.expect(std.mem.find(u8, all, "licenses/clay-LICENSE.md") != null);
    try testing.expect(std.mem.find(u8, all, "licenses/twilight-LICENSE") != null);
    try testing.expect(std.mem.find(u8, all, "licenses/zig-LICENSE") == null);
    try testing.expect(std.mem.find(u8, all, "ymir-server") == null);
}

test "gui release plan: Windows ships ymir-gui.exe and Windows-only licences" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const release: Release = .{ .system = .{ .os = .windows, .arch = .x86_64 } };
    try testing.expectEqualStrings("ymir-gui-V-windows-x86_64", try release.name(arena, "V"));
    const list = try files(arena, release);
    try testing.expectEqualStrings("ymir-gui.exe", list[0].dest);
    var names: std.ArrayList([]const u8) = .empty;
    for (list) |file| try names.append(arena, file.dest);
    const all = try std.mem.join(arena, "\n", names.items);
    try testing.expect(std.mem.find(u8, all, "licenses/zig-LICENSE") != null);
    try testing.expect(std.mem.find(u8, all, "licenses/wuffs-LICENSE") != null);
}
