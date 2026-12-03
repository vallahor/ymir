//! The release plan that build.zig (add_release) and the dry check (tools/release/dry.zig) share:
//! the systems, the folder name, the files of a release folder with their sources, and the
//! licence of each package built into the binaries. It reads no file and runs nothing.
//!
//! A release folder `ymir-VERSION-OS-ARCH` (docs/install.md "The release folder") holds
//! ymir-server, ymir-tui (not on Windows yet), ymir (the print client on POSIX, the GUI with
//! -Dgui), libfff_c.* and its licence, LICENSE, THIRD_PARTY.md, licenses/ and SHA256SUMS.
//! The variant without the fff library ends in `-nofff`: `ymir-server update --install` takes
//! only `ymir-VERSION-OS-ARCH.zip`, the variant with it.
const std = @import("std");

/// The fff release of the npm packages in build.zig.zon.
pub const FFF_VERSION = "0.11.0";
/// The repository of `ymir-server update --check` in a release build.
pub const REPO_DEFAULT = "vallahor/ymir";
/// The glibc of a Linux release: the lowest version that the symbols of the binaries need (pow in
/// libm, GLIBC_2.29; docs/install.md). Without it, Zig links the glibc of the build machine, and a
/// release built on a newer system does not start on an older one.
pub const GLIBC: std.SemanticVersion = .{ .major = 2, .minor = 29, .patch = 0 };
/// The walk over the build.zig.zon files stops at these limits.
pub const DEPTH_MAX: u32 = 4;
pub const DEPENDENCIES_MAX: u32 = 256;

pub const Os = enum { macos, linux, windows };
pub const Arch = enum { aarch64, x86_64 };

pub const System = struct {
    os: Os,
    arch: Arch,

    /// The -Dtarget of the release build.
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

/// The systems of `zig build release_all`.
pub const SYSTEMS = [_]System{
    .{ .os = .macos, .arch = .aarch64 },
    .{ .os = .macos, .arch = .x86_64 },
    .{ .os = .linux, .arch = .x86_64 },
    .{ .os = .linux, .arch = .aarch64 },
    .{ .os = .windows, .arch = .x86_64 },
    .{ .os = .windows, .arch = .aarch64 },
};

/// The binaries that link a package.
pub const Binaries = packed struct(u3) {
    server: bool = false,
    tui: bool = false,
    gui: bool = false,
};

/// One release: its system and its variant.
pub const Release = struct {
    system: System,
    /// ymir is the GUI (-Dgui); without it, the print client on POSIX and none on Windows.
    gui: bool,
    /// The variant with the fff library.
    fff: bool,
    /// A tester release with a Debug GUI: the name ends in `-debug`.
    gui_debug: bool = false,

    /// The binaries of the release that licences count: ymir counts only as the GUI.
    pub fn ships(release: Release) Binaries {
        return .{ .server = true, .tui = release.system.os != .windows, .gui = release.gui };
    }

    /// `ymir-VERSION-OS-ARCH`, then `-nofff` for the variant without fff and `-debug` for a
    /// Debug GUI.
    pub fn name(
        release: Release,
        arena: std.mem.Allocator,
        version: []const u8,
    ) std.mem.Allocator.Error![]u8 {
        return arena.print("ymir-{s}-{t}-{t}{s}{s}", .{
            version,
            release.system.os,
            release.system.arch,
            if (release.fff) "" else "-nofff",
            if (release.gui_debug) "-debug" else "",
        });
    }

    pub fn exe_suffix(release: Release) []const u8 {
        return if (release.system.os == .windows) ".exe" else "";
    }
};

/// The name of the fff library beside ymir-server (server/src/search/fff.zig LIBRARY_NAME).
pub fn fff_name(os: Os) []const u8 {
    return switch (os) {
        .macos => "libfff_c.dylib",
        .linux => "libfff_c.so",
        .windows => "libfff_c.dll",
    };
}

/// The npm package of fff for a system (build.zig.zon) and the library file in it: the Windows
/// package names it fff_c.dll.
pub fn fff_package(system: System) struct { []const u8, []const u8 } {
    return switch (system.os) {
        .macos => .{ switch (system.arch) {
            .aarch64 => "fff_darwin_arm64",
            .x86_64 => "fff_darwin_x64",
        }, "libfff_c.dylib" },
        .linux => .{ switch (system.arch) {
            .aarch64 => "fff_linux_arm64_gnu",
            .x86_64 => "fff_linux_x64_gnu",
        }, "libfff_c.so" },
        .windows => .{ switch (system.arch) {
            .aarch64 => "fff_win32_arm64",
            .x86_64 => "fff_win32_x64",
        }, "fff_c.dll" },
    };
}

/// A binary that the build makes.
pub const Built = enum { server, tui, ymir };

/// Where a file of the folder comes from.
pub const Source = union(enum) {
    built: Built,
    /// The fff library: -Drelease_fff=PATH, else the npm package of the system.
    fff,
    /// A file of this repository.
    repo: []const u8,
    /// `file` of the dependency `package` ("ghostty/uucode": a dependency of that package).
    package: struct { package: []const u8, file: []const u8 },
};

pub const File = struct { dest: []const u8, source: Source };

/// The licence of a package that goes into a binary, one entry per licence file. `package` is a
/// dependency of build.zig.zon (a path "ghostty/uucode" is a dependency of that package's
/// build.zig.zon). The licence is `file` of the package, or `repo`, a file of this repository
/// for a package that has no licence file, or none for a `public_domain` package. `into`: the
/// binaries that link the package; `windows`: those that link it on Windows, when they differ.
/// `name` is the name THIRD_PARTY.md uses and the release file licenses/NAME-LICENSE.
pub const Licence = struct {
    name: []const u8,
    package: ?[]const u8 = null,
    file: ?[]const u8 = null,
    repo: ?[]const u8 = null,
    public_domain: bool = false,
    into: Binaries,
    windows: ?Binaries = null,
    /// The licence goes beside the library as libfff_c-LICENSE (not in the -nofff variant), not
    /// in licenses/.
    beside: bool = false,
    /// Packages that the licence covers too.
    covers: []const []const u8 = &.{},

    /// Whether a binary of `release` links the package.
    pub fn shipped(licence: Licence, release: Release) bool {
        const ships = release.ships();
        const links = if (release.system.os == .windows)
            licence.windows orelse licence.into
        else
            licence.into;
        return (links.server and ships.server) or (links.tui and ships.tui) or
            (links.gui and ships.gui);
    }

    /// The release file: licenses/NAME-LICENSE and the extension of the source file.
    pub fn dest(licence: Licence, arena: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const path = licence.file orelse licence.repo orelse unreachable;
        return arena.print("licenses/{s}-LICENSE{s}", .{
            licence.name,
            std.fs.path.extension(path),
        });
    }

    /// Where the licence file comes from; null for a public-domain package.
    pub fn source(licence: Licence) ?Source {
        if (licence.file) |file| {
            return .{ .package = .{ .package = licence.package.?, .file = file } };
        }
        if (licence.repo) |repo| return .{ .repo = repo };
        std.debug.assert(licence.public_domain);
        return null;
    }
};

const SERVER: Binaries = .{ .server = true };
const CLIENTS: Binaries = .{ .tui = true, .gui = true };
const GUI: Binaries = .{ .gui = true };
const TERMINAL: Binaries = .{ .server = true, .tui = true };

pub const LICENSES = [_]Licence{
    .{ .name = "tree-sitter", .package = "tree_sitter", .file = "LICENSE", .into = SERVER },
    .{
        .name = "tree-sitter-icu",
        .package = "tree_sitter",
        .file = "src/unicode/LICENSE",
        .into = SERVER,
    },
    .{ .name = "tree-sitter-lua", .package = "grammar_lua", .file = "LICENSE.md", .into = SERVER },
    .{
        .name = "tree-sitter-d2ca8efb",
        .package = "grammar_odin",
        .file = "LICENSE",
        .into = SERVER,
    },
    .{
        .name = "zed-queries-d2ca8efb",
        .repo = "server/src/syntax/queries/odin/LICENSE-zed",
        .into = SERVER,
    },
    .{ .name = "tree-sitter-go", .package = "grammar_go", .file = "LICENSE", .into = SERVER },
    .{ .name = "tree-sitter-rust", .package = "grammar_rust", .file = "LICENSE", .into = SERVER },
    .{ .name = "tree-sitter-cpp", .package = "grammar_cpp", .file = "LICENSE", .into = SERVER },
    .{ .name = "tree-sitter-java", .package = "grammar_java", .file = "LICENSE", .into = SERVER },
    .{
        .name = "tree-sitter-c-sharp",
        .package = "grammar_csharp",
        .file = "LICENSE",
        .into = SERVER,
    },
    .{ .name = "tree-sitter-ruby", .package = "grammar_ruby", .file = "LICENSE", .into = SERVER },
    .{ .name = "tree-sitter-php", .package = "grammar_php", .file = "LICENSE", .into = SERVER },
    .{ .name = "tree-sitter-yaml", .package = "grammar_yaml", .file = "LICENSE", .into = SERVER },
    .{ .name = "tree-sitter-c", .repo = "server/vendor/tree_sitter/c/LICENSE", .into = SERVER },
    .{
        .name = "tree-sitter-python",
        .package = "grammar_python",
        .file = "LICENSE",
        .into = SERVER,
    },
    .{ .name = "tree-sitter-json", .package = "grammar_json", .file = "LICENSE", .into = SERVER },
    .{
        .name = "tree-sitter-markdown",
        .package = "grammar_markdown",
        .file = "LICENSE",
        .into = SERVER,
    },
    .{ .name = "tree-sitter-bash", .package = "grammar_bash", .file = "LICENSE", .into = SERVER },
    .{
        .name = "tree-sitter-javascript",
        .repo = "server/vendor/tree_sitter/javascript/LICENSE",
        .into = SERVER,
    },
    .{
        .name = "tree-sitter-typescript",
        .repo = "server/vendor/tree_sitter/typescript/LICENSE",
        .into = SERVER,
    },
    .{ .name = "tree-sitter-toml", .package = "grammar_toml", .file = "LICENSE", .into = SERVER },
    .{ .name = "tree-sitter-html", .package = "grammar_html", .file = "LICENSE", .into = SERVER },
    .{ .name = "tree-sitter-css", .package = "grammar_css", .file = "LICENSE", .into = SERVER },
    .{
        .name = "tree-sitter-dockerfile",
        .package = "grammar_dockerfile",
        .file = "LICENSE",
        .into = SERVER,
    },
    .{ .name = "tree-sitter-make", .package = "grammar_make", .file = "LICENSE", .into = SERVER },
    .{
        .name = "tree-sitter-gitignore",
        .package = "grammar_gitignore",
        .file = "LICENSE",
        .into = SERVER,
    },
    .{
        .name = "tree-sitter-gitattributes",
        .package = "grammar_gitattributes",
        .file = "LICENSE",
        .into = SERVER,
    },
    .{
        .name = "tree-sitter-git-config",
        .package = "grammar_gitconfig",
        .file = "LICENSE",
        .into = SERVER,
    },
    .{
        .name = "git-firefly-queries",
        .repo = "server/src/syntax/queries/gitignore/LICENSE-git-firefly",
        .into = SERVER,
    },
    // The published crate holds no licence file; the copy is the grammar repository's LICENSE.
    .{
        .name = "tree-sitter-zig",
        .package = "grammar_zig",
        .repo = "licenses/tree-sitter-zig-LICENSE",
        .into = SERVER,
    },
    // The PNG codec of read_image: three stb headers, one licence (server/vendor/stb/ORIGIN.md).
    .{ .name = "stb_image", .repo = "server/vendor/stb/LICENSE", .into = SERVER },
    // macOS links the system library instead; the amalgamation goes into the other targets.
    .{ .name = "SQLite", .package = "sqlite", .public_domain = true, .into = SERVER },
    // Both clients link clay: a GUI release ships its licence also on Windows, where no
    // ymir-tui ships.
    .{ .name = "clay", .package = "clay", .file = "LICENSE.md", .into = CLIENTS },
    // ghostty-vt: the TUI's terminal and the script library's pty.spawn in the server, not on
    // Windows. The Windows GUI links Ghostty's wuffs package. `covers`: Ghostty's own package
    // folders, under the same licence.
    .{
        .name = "ghostty",
        .package = "ghostty",
        .file = "LICENSE",
        .into = TERMINAL,
        .windows = GUI,
        .covers = &.{"ghostty/wuffs"},
    },
    .{
        .name = "uucode",
        .package = "ghostty/uucode",
        .file = "LICENSE.md",
        .into = TERMINAL,
        .windows = .{},
    },
    // uucode's LICENSE.md names these two files, which its package does not hold: the copies are
    // the files of the uucode repository at the commit Ghostty pins.
    .{
        .name = "uucode-unicode",
        .package = "ghostty/uucode",
        .repo = "licenses/uucode-LICENSE_unicode",
        .into = TERMINAL,
        .windows = .{},
    },
    .{
        .name = "uucode-hoehrmann",
        .package = "ghostty/uucode",
        .repo = "licenses/uucode-LICENSE_Bjoern_Hoehrmann",
        .into = TERMINAL,
        .windows = .{},
    },
    // The image decoders of ghostty-vt's Kitty graphics and of the Windows GUI: MIT or
    // Apache-2.0; the release takes MIT.
    .{
        .name = "wuffs",
        .package = "ghostty/wuffs/wuffs",
        .file = "LICENSE-MIT",
        .into = TERMINAL,
        .windows = GUI,
    },
    .{ .name = "SDL", .package = "sdl", .file = "LICENSE.txt", .into = GUI },
    .{ .name = "stb_truetype", .package = "stb", .file = "LICENSE", .into = GUI },
    // The Windows GUI links a patched Io/Threaded.zig of Zig's std (shared/io_threaded.zig).
    .{ .name = "zig", .repo = "licenses/zig-LICENSE", .into = .{}, .windows = GUI },
    .{
        .name = "SourceSans3",
        .package = "font_sans",
        .repo = "ui/gui/fonts/SourceSans3-LICENSE.md",
        .into = GUI,
    },
    .{
        .name = "SourceCodePro",
        .package = "font_mono",
        .repo = "ui/gui/fonts/SourceCodePro-LICENSE.md",
        .into = GUI,
    },
    .{ .name = "lucide", .repo = "ui/gui/icons/LICENSE", .into = GUI },
    .{ .name = "JetBrains-icons", .repo = "ui/gui/icons/LICENSE-jetbrains-icons", .into = GUI },
    .{ .name = "octicons", .repo = "ui/gui/icons/LICENSE-octicons", .into = GUI },
} ++ theme_licences() ++ [_]Licence{
    // fff, the file search library beside ymir-server: MIT. The npm package of each system holds
    // only the library and package.json ("license": "MIT"); the copy is the fff repository's
    // LICENSE.
    .{
        .name = "fff",
        .repo = "licenses/fff-LICENSE",
        .into = SERVER,
        .beside = true,
        .covers = &.{
            "fff_darwin_arm64",    "fff_darwin_x64",     "fff_linux_x64_gnu",
            "fff_linux_arm64_gnu", "fff_linux_x64_musl", "fff_linux_arm64_musl",
            "fff_win32_x64",       "fff_win32_arm64",
        },
    },
};

/// The colors of the theme presets (ui/ymui/themes.zig): licenses/NAME-LICENSE.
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
        licence.* = .{ .name = theme, .repo = "licenses/" ++ theme ++ "-LICENSE", .into = CLIENTS };
    }
    return result;
}

/// The dependencies that no binary links, each with the reason. Every dependency of
/// build.zig.zon, and of each package that LICENSES names, is in LICENSES or here: the dry check
/// fails on any other.
pub const NOT_LINKED = [_]struct { []const u8, []const []const u8 }{
    .{
        "a tool of the build: the C header translation",
        &.{ "ghostty/translate_c", "ghostty/aro", "ghostty/wuffs/translate_c" },
    },
    .{ "the test images of Ghostty's wuffs package", &.{"ghostty/wuffs/pixels"} },
    .{
        "the SIMD code, which ymir turns off (-Dsimd=false)",
        &.{ "ghostty/highway", "ghostty/simdutf" },
    },
    .{ "ghostty-vt is built without Oniguruma", &.{"ghostty/oniguruma"} },
    .{ "the Ghostty application, not the ghostty-vt module", &.{
        "ghostty/libxev",            "ghostty/vaxis",
        "ghostty/zigimg",            "ghostty/z2d",
        "ghostty/zig_objc",          "ghostty/zig_js",
        "ghostty/zig_wayland",       "ghostty/zf",
        "ghostty/zf_vaxis",          "ghostty/zf_vaxis_zigimg",
        "ghostty/zf_vaxis_uucode",   "ghostty/gobject",
        "ghostty/dcimgui",           "ghostty/fontconfig",
        "ghostty/freetype",          "ghostty/gtk4_layer_shell",
        "ghostty/harfbuzz",          "ghostty/libintl",
        "ghostty/libpng",            "ghostty/macos",
        "ghostty/opengl",            "ghostty/sentry",
        "ghostty/zlib",              "ghostty/glslang",
        "ghostty/spirv_cross",       "ghostty/wayland",
        "ghostty/wayland_protocols", "ghostty/plasma_wayland_protocols",
        "ghostty/jetbrains_mono",    "ghostty/nerd_fonts_symbols_only",
        "ghostty/apple_sdk",         "ghostty/android_ndk",
        "ghostty/iterm2_themes",
    } },
    .{ "the Linux headers of SDL's build", &.{"sdl/sdl_linux_deps"} },
};

pub const Dependency = enum { not_linked, linked, unknown };

/// Whether a dependency ("ghostty/uucode") goes into a binary: a package of LICENSES (or one
/// that a licence covers), one of NOT_LINKED, or neither.
pub fn dependency_kind(dependency: []const u8) Dependency {
    for (NOT_LINKED) |entry| {
        for (entry[1]) |package| {
            if (std.mem.eql(u8, package, dependency)) return .not_linked;
        }
    }
    for (LICENSES) |licence| {
        if (licence.package) |package| {
            if (std.mem.eql(u8, package, dependency)) return .linked;
        }
        for (licence.covers) |package| {
            if (std.mem.eql(u8, package, dependency)) return .linked;
        }
    }
    return .unknown;
}

/// The files of the folder in plan order, without SHA256SUMS.
pub fn files(arena: std.mem.Allocator, release: Release) std.mem.Allocator.Error![]File {
    var list: std.ArrayList(File) = .empty;
    const exe = release.exe_suffix();
    const windows = release.system.os == .windows;
    try list.append(arena, .{
        .dest = try arena.print("ymir-server{s}", .{exe}),
        .source = .{ .built = .server },
    });
    if (!windows) try list.append(arena, .{ .dest = "ymir-tui", .source = .{ .built = .tui } });
    if (!windows or release.gui) {
        try list.append(arena, .{
            .dest = try arena.print("ymir{s}", .{exe}),
            .source = .{ .built = .ymir },
        });
    }
    if (release.fff) {
        try list.append(arena, .{ .dest = fff_name(release.system.os), .source = .fff });
        for (LICENSES) |licence| {
            if (!licence.beside) continue;
            try list.append(arena, .{
                .dest = "libfff_c-LICENSE",
                .source = .{ .repo = licence.repo.? },
            });
        }
    }
    try list.append(arena, .{ .dest = "LICENSE", .source = .{ .repo = "LICENSE" } });
    try list.append(arena, .{ .dest = "THIRD_PARTY.md", .source = .{ .repo = "THIRD_PARTY.md" } });
    if (windows) {
        try list.append(arena, .{
            .dest = "TESTERS.md",
            .source = .{ .repo = "docs/testers-windows.md" },
        });
    }
    for (LICENSES) |licence| {
        if (licence.beside or !licence.shipped(release)) continue;
        const source = licence.source() orelse continue;
        try list.append(arena, .{ .dest = try licence.dest(arena), .source = source });
    }
    return list.items;
}

/// A dependency of a build.zig.zon: its package hash or its relative path.
pub const ZonDependency = struct {
    name: []const u8,
    hash: ?[]const u8,
    path: ?[]const u8,
};

/// The dependencies of a build.zig.zon text, in file order.
pub fn zon_dependencies(
    arena: std.mem.Allocator,
    text: [:0]const u8,
) error{ OutOfMemory, BadZon, TooManyDependencies }![]ZonDependency {
    var tree = try std.zig.Ast.parse(arena, text, .{ .mode = .zon });
    defer tree.deinit(arena);
    const zoir = try std.zig.ZonGen.generate(arena, tree, .{});
    defer zoir.deinit(arena);
    if (zoir.hasCompileErrors()) return error.BadZon;
    const dependencies = field(&zoir, .root, "dependencies") orelse return &.{};
    const fields = switch (dependencies.get(&zoir)) {
        .struct_literal => |literal| literal,
        .empty_literal => return &.{},
        else => return error.BadZon,
    };
    if (fields.names.len > DEPENDENCIES_MAX) return error.TooManyDependencies;
    const result = try arena.alloc(ZonDependency, fields.names.len);
    for (fields.names, result, 0..) |name, *dependency, index| {
        const value = fields.vals.at(@intCast(index));
        dependency.* = .{
            .name = try arena.dupe(u8, name.get(&zoir)),
            .hash = try string_field(arena, &zoir, value, "hash"),
            .path = try string_field(arena, &zoir, value, "path"),
        };
    }
    return result;
}

fn field(
    zoir: *const std.zig.Zoir,
    node: std.zig.Zoir.Node.Index,
    name: []const u8,
) ?std.zig.Zoir.Node.Index {
    const literal = switch (node.get(zoir)) {
        .struct_literal => |literal| literal,
        else => return null,
    };
    for (literal.names, 0..) |field_name, index| {
        if (std.mem.eql(u8, field_name.get(zoir), name)) return literal.vals.at(@intCast(index));
    }
    return null;
}

fn string_field(
    arena: std.mem.Allocator,
    zoir: *const std.zig.Zoir,
    node: std.zig.Zoir.Node.Index,
    name: []const u8,
) error{ OutOfMemory, BadZon }!?[]const u8 {
    const value = field(zoir, node, name) orelse return null;
    return switch (value.get(zoir)) {
        .string_literal => |text| try arena.dupe(u8, text),
        else => error.BadZon,
    };
}

const testing = std.testing;

fn expect_dests(expected: []const []const u8, actual: []const File) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |dest, file| try testing.expectEqualStrings(dest, file.dest);
}

// no reference test: build tool moved from tools/release.lua; proof:
// .ymir/local/runs/yw_c98b5339d2124914/files-lua-fff.txt and files-zig-fff.txt
test "release plan: the macOS folder has the binaries, fff and the server and TUI licences" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const release: Release = .{
        .system = .{ .os = .macos, .arch = .aarch64 },
        .gui = false,
        .fff = true,
    };
    try testing.expectEqualStrings(
        "ymir-2026.w49.d3.a1-nightly-macos-aarch64",
        try release.name(arena, "2026.w49.d3.a1-nightly"),
    );
    const list = try files(arena, release);
    try expect_dests(&.{
        "ymir-server",    "ymir-tui",                     "ymir",
        "libfff_c.dylib", "libfff_c-LICENSE",             "LICENSE",
        "THIRD_PARTY.md", "licenses/tree-sitter-LICENSE", "licenses/tree-sitter-icu-LICENSE",
    }, list[0..9]);
    try testing.expectEqual(Source.fff, list[3].source);
    var names: std.ArrayList([]const u8) = .empty;
    for (list) |file| try names.append(arena, file.dest);
    const all = try std.mem.join(arena, "\n", names.items);
    // No GUI licence without -Dgui; the TUI's terminal and the themes ship; SQLite has no file.
    try testing.expect(std.mem.find(u8, all, "licenses/SDL") == null);
    try testing.expect(std.mem.find(u8, all, "licenses/zig-LICENSE") == null);
    try testing.expect(std.mem.find(u8, all, "SQLite") == null);
    try testing.expect(std.mem.find(u8, all, "licenses/ghostty-LICENSE\n") != null);
    try testing.expect(std.mem.find(u8, all, "licenses/tree-sitter-lua-LICENSE.md\n") != null);
    try testing.expect(std.mem.endsWith(u8, all, "licenses/twilight-LICENSE"));
}

// no reference test: build tool moved from tools/release.lua; proof:
// .ymir/local/runs/yw_c98b5339d2124914/files-lua-fff.txt and files-zig-fff.txt
test "release plan: the -nofff variant has no library and no library licence, and its own name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const system: System = .{ .os = .linux, .arch = .x86_64 };
    const with: Release = .{ .system = system, .gui = false, .fff = true };
    const without: Release = .{ .system = system, .gui = false, .fff = false };
    try testing.expectEqualStrings(
        "ymir-V-linux-x86_64-nofff",
        try without.name(arena, "V"),
    );
    const with_files = try files(arena, with);
    const without_files = try files(arena, without);
    try testing.expectEqual(with_files.len - 2, without_files.len);
    for (without_files) |file| {
        try testing.expect(file.source != .fff);
        try testing.expect(!std.mem.startsWith(u8, file.dest, "libfff_c"));
    }
    try testing.expectEqualStrings("x86_64-linux-gnu.2.29", system.zig_target());
}

// no reference test: build tool moved from tools/release.lua; proof:
// .ymir/local/runs/yw_c98b5339d2124914/files-lua-fff.txt and files-zig-fff.txt
test "release plan: Windows ships the GUI and its licences, and no TUI or terminal licence" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const release: Release = .{
        .system = .{ .os = .windows, .arch = .aarch64 },
        .gui = true,
        .fff = true,
        .gui_debug = true,
    };
    try testing.expectEqualStrings(
        "ymir-V-windows-aarch64-debug",
        try release.name(arena, "V"),
    );
    const list = try files(arena, release);
    try expect_dests(&.{
        "ymir-server.exe", "ymir.exe",   "libfff_c.dll", "libfff_c-LICENSE", "LICENSE",
        "THIRD_PARTY.md",  "TESTERS.md",
    }, list[0..7]);
    var names: std.ArrayList([]const u8) = .empty;
    for (list) |file| try names.append(arena, file.dest);
    const all = try std.mem.join(arena, "\n", names.items);
    for ([_][]const u8{
        "licenses/SDL-LICENSE.txt\n", "licenses/stb_truetype-LICENSE\n",
        "licenses/zig-LICENSE\n",     "licenses/ghostty-LICENSE\n",
        "licenses/wuffs-LICENSE\n",   "licenses/clay-LICENSE.md\n",
    }) |dest| try testing.expect(std.mem.find(u8, all, dest) != null);
    try testing.expect(std.mem.find(u8, all, "uucode") == null);
    try testing.expect(std.mem.find(u8, all, "ymir-tui") == null);
}

// no reference test: build tool moved from tools/release.lua; proof:
// .ymir/local/runs/yw_c98b5339d2124914/dry-lua.txt and dry-zig.txt
test "release plan: each dependency is linked, not linked or unknown" {
    try testing.expectEqual(Dependency.linked, dependency_kind("ghostty/uucode"));
    try testing.expectEqual(Dependency.linked, dependency_kind("ghostty/wuffs"));
    try testing.expectEqual(Dependency.linked, dependency_kind("fff_win32_x64"));
    try testing.expectEqual(Dependency.not_linked, dependency_kind("sdl/sdl_linux_deps"));
    try testing.expectEqual(Dependency.unknown, dependency_kind("ghostty/unknown"));
}

// no reference test: build tool moved from tools/release.lua; proof:
// .ymir/local/runs/yw_c98b5339d2124914/dry-lua.txt and dry-zig.txt
test "release plan: the dependencies of a build.zig.zon, with a hash or a path" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\.{
        \\    .name = .demo,
        \\    .version = "0.0.0",
        \\    // a comment with a brace {
        \\    .dependencies = .{
        \\        .one = .{ .url = "https://example.com/a.tar.gz", .hash = "N-V-one" },
        \\        .two = .{ .path = "two" },
        \\    },
        \\    .paths = .{""},
        \\}
    ;
    const dependencies = try zon_dependencies(arena, text);
    try testing.expectEqual(2, dependencies.len);
    try testing.expectEqualStrings("one", dependencies[0].name);
    try testing.expectEqualStrings("N-V-one", dependencies[0].hash.?);
    try testing.expectEqual(null, dependencies[0].path);
    try testing.expectEqualStrings("two", dependencies[1].name);
    try testing.expectEqualStrings("two", dependencies[1].path.?);
    try testing.expectEqual(0, (try zon_dependencies(arena, ".{ .name = .x }")).len);
    try testing.expectError(error.BadZon, zon_dependencies(arena, ".{ .dependencies = 1 + }"));
}
