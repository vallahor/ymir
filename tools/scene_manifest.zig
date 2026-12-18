//! The manifest of one scene render, `<out>/<os>/manifest.json` (docs/design/titan-testing.md
//! section 8.1): tools/render_scenes.zig writes it and tools/compare_scenes.zig reads it.

const std = @import("std");

pub const SCHEMA_VERSION: u32 = 1;
pub const FILE_NAME = "manifest.json";
/// The images of one manifest.
pub const IMAGES_MAX = 4096;

pub const Backend = enum { software, gpu };
pub const Mode = enum { dark, light };

pub const Image = struct {
    file: []const u8,
    scene: []const u8,
    theme: []const u8,
    mode: Mode,
    scale: u32,
    width: u32,
    height: u32,
    sha256: []const u8,
};

pub const Manifest = struct {
    schema_version: u32,
    os: std.Target.Os.Tag,
    arch: std.Target.Cpu.Arch,
    renderer_backend: Backend,
    git_commit: []const u8,
    images: []const Image,
};

pub const Sha256Hex = [std.crypto.hash.sha2.Sha256.digest_length * 2]u8;

pub fn sha256_hex(bytes: []const u8) Sha256Hex {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

test "scene_manifest: a manifest round-trips through JSON" {
    const gpa = std.testing.allocator;
    const images = [_]Image{.{
        .file = "button@1x-default-dark.png",
        .scene = "button",
        .theme = "default",
        .mode = .dark,
        .scale = 1,
        .width = 2,
        .height = 3,
        .sha256 = &sha256_hex("png"),
    }};
    const manifest: Manifest = .{
        .schema_version = SCHEMA_VERSION,
        .os = .linux,
        .arch = .x86_64,
        .renderer_backend = .software,
        .git_commit = "abc",
        .images = &images,
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.json.Stringify.value(manifest, .{}, &out.writer);
    const parsed = try std.json.parseFromSlice(Manifest, gpa, out.written(), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(std.Target.Os.Tag.linux, parsed.value.os);
    try std.testing.expectEqual(Mode.dark, parsed.value.images[0].mode);
    try std.testing.expectEqualStrings(images[0].sha256, parsed.value.images[0].sha256);
}
