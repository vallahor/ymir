//! Native Zig cross-platform packaging tool for `ymir-gui` (`zig build package_gui`).
//!
//!   package_gui --os macos|windows|linux --bin <path> --out <dir> --version <semver>
//!               [--dmg] [--third-party <path>] [--license <path>]
//!
//! Stages platform-native GUI distributions and writes standard archives in 100% native Zig:
//! - macOS: `Ymir.app` bundle (`Info.plist`, `Contents/MacOS/ymir-gui` mode 0755, resources)
//!   plus optional `.dmg` creation via `hdiutil create` when `--dmg` is passed on macOS.
//! - Windows: `ymir-gui-<version>-windows-x64/` staging tree, WiX v4 `ymir-gui.wxs` MSI manifest,
//!   and a standard stored `.zip` archive (local file header + central directory + EOCD + CRC32).
//! - Linux: `Ymir.AppDir/` (`AppRun`, `ymir.desktop`, `usr/bin/ymir-gui`, docs) and a standard
//!   POSIX ustar `.tar` archive.

const std = @import("std");
const builtin = @import("builtin");
const safe_root = @import("safe_root");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Crc32 = std.hash.Crc32;

const USAGE =
    \\usage: package_gui --os macos|windows|linux --bin <path> --out <dir> --version <semver>
    \\                   [--dmg] [--third-party <path>] [--license <path>]
    \\
;

/// Closed set of supported packaging target operating systems.
pub const TargetOs = enum(u8) {
    macos,
    windows,
    linux,
};

/// Closed set of packaging artifact formats produced by this tool.
pub const Format = enum(u8) {
    app_bundle,
    dmg,
    zip,
    wix_wxs,
    appdir,
    tarball,
};

const Flag = enum {
    dmg,
};

const ValueFlag = enum {
    os,
    bin,
    out,
    version,
    @"third-party",
    license,
};

pub const Options = struct {
    target_os: TargetOs,
    bin_path: []const u8,
    out_dir: []const u8,
    version: []const u8,
    dmg: bool = false,
    third_party_path: []const u8 = "THIRD_PARTY.md",
    license_path: []const u8 = "LICENSE",
};

pub const ParseError = error{
    Usage,
};

pub const ZipError = Allocator.Error || error{
    TooManyEntries,
    EntryNameTooLong,
    EntryTooLarge,
    ArchiveTooLarge,
};

pub const TarError = Allocator.Error || error{
    PathTooLong,
    FileTooLarge,
};

pub const PackageError = Allocator.Error || ZipError || TarError || error{
    IoFailed,
    DmgRequiresMacos,
    HdiutilFailed,
    InvalidVersion,
};

pub const PackageSummary = struct {
    target_os: TargetOs,
    primary_format: Format,
    secondary_format: ?Format = null,
    staged_path: []const u8,
    archive_path: ?[]const u8 = null,
    manifest_path: ?[]const u8 = null,
};

/// Standard ZIP signature constants (PKWARE APPNOTE).
pub const ZIP_LOCAL_HEADER_SIG: u32 = 0x04034b50;
pub const ZIP_CENTRAL_HEADER_SIG: u32 = 0x02014b50;
pub const ZIP_EOCD_SIG: u32 = 0x06054b50;
pub const ZIP_VERSION_NEEDED: u16 = 20;
pub const ZIP_VERSION_MADE_BY_UNIX: u16 = (3 << 8) | 20;
pub const ZIP_FLAG_UTF8: u16 = 0x0800;
pub const ZIP_METHOD_STORED: u16 = 0;
/// Fixed deterministic DOS date/time (1980-01-01 00:00:00).
pub const ZIP_DOS_DATE: u16 = (0 << 9) | (1 << 5) | 1;
pub const ZIP_DOS_TIME: u16 = 0;
pub const ZIP_MAX_ENTRIES: usize = std.math.maxInt(u16);
pub const ZIP_MAX_NAME_BYTES: usize = 1024;
pub const MAX_STAGE_FILE_BYTES: usize = 256 << 20;

/// POSIX ustar block size.
pub const TAR_BLOCK_SIZE: usize = 512;

pub const ZipEntry = struct {
    name: []const u8,
    data: []const u8,
    executable: bool = false,
};

pub const TarEntry = struct {
    name: []const u8,
    data: []const u8,
    mode: u32 = 0o644,
    is_dir: bool = false,
};

pub const VerifiedZip = struct {
    entry_count: u16,
    central_dir_offset: u32,
    central_dir_size: u32,
};

pub const VerifiedTar = struct {
    entry_count: usize,
    total_payload_bytes: usize,
};

pub const MainError = Allocator.Error || Io.Writer.Error || error{Unexpected};

pub fn main(init: std.process.Init) MainError!u8 {
    const io = init.io;
    const gpa = init.gpa;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const args = try init.minimal.args.toSlice(arena);

    var stdout_buf: [4096]u8 = undefined;
    var stdout_file = Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_file.interface;
    defer out.flush() catch |err| std.log.err("stdout flush: {t}", .{err});

    var why: []const u8 = "";
    const options = parse_args(args[1..], &why) catch {
        var stderr_buf: [1024]u8 = undefined;
        var stderr_file = Io.File.stderr().writer(io, &stderr_buf);
        try stderr_file.interface.print("package_gui: {s}\n{s}", .{ why, USAGE });
        try stderr_file.interface.flush();
        return 2;
    };

    const summary = package_gui(gpa, arena, io, options) catch |err| {
        var stderr_buf: [1024]u8 = undefined;
        var stderr_file = Io.File.stderr().writer(io, &stderr_buf);
        try stderr_file.interface.print("package_gui: failed ({t})\n", .{err});
        try stderr_file.interface.flush();
        return 1;
    };

    try out.print(
        "package_gui: os={s} format={s} staged={s}\n",
        .{ @tagName(summary.target_os), @tagName(summary.primary_format), summary.staged_path },
    );
    if (summary.manifest_path) |manifest| {
        try out.print("package_gui: manifest={s}\n", .{manifest});
    }
    if (summary.archive_path) |archive| {
        try out.print("package_gui: archive={s}\n", .{archive});
    }
    return 0;
}

fn usage(why: *[]const u8, reason: []const u8) ParseError {
    why.* = reason;
    return error.Usage;
}

/// Parses CLI flags using closed enums (`TargetOs`, `Flag`, `ValueFlag`).
pub fn parse_args(args: []const []const u8, why: *[]const u8) ParseError!Options {
    var target_os: ?TargetOs = null;
    var bin_path: ?[]const u8 = null;
    var out_dir: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var dmg = false;
    var third_party: []const u8 = "THIRD_PARTY.md";
    var license: []const u8 = "LICENSE";

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const name = std.mem.cutPrefix(u8, arg, "--") orelse
            return usage(why, "unknown argument");
        if (std.meta.stringToEnum(Flag, name)) |flag| {
            switch (flag) {
                .dmg => dmg = true,
            }
            continue;
        }
        const value_flag = std.meta.stringToEnum(ValueFlag, name) orelse
            return usage(why, "unknown option");
        i += 1;
        if (i >= args.len) return usage(why, "option requires a value");
        const val = args[i];
        switch (value_flag) {
            .os => {
                target_os = std.meta.stringToEnum(TargetOs, val) orelse
                    return usage(why, "--os must be macos, windows, or linux");
            },
            .bin => bin_path = val,
            .out => out_dir = val,
            .version => {
                if (val.len == 0) return usage(why, "--version cannot be empty");
                version = val;
            },
            .@"third-party" => third_party = val,
            .license => license = val,
        }
    }

    const os = target_os orelse return usage(why, "missing required --os");
    const bin = bin_path orelse return usage(why, "missing required --bin");
    const out = out_dir orelse return usage(why, "missing required --out");
    const ver = version orelse return usage(why, "missing required --version");
    if (dmg and os != .macos) {
        return usage(why, "--dmg is valid only with --os macos");
    }

    return .{
        .target_os = os,
        .bin_path = bin,
        .out_dir = out,
        .version = ver,
        .dmg = dmg,
        .third_party_path = third_party,
        .license_path = license,
    };
}

/// Validates a semantic version string (`MAJOR.MINOR.PATCH` with optional prerelease/build
/// identifiers restricted to `[0-9A-Za-z.-]` and no empty segments or path traversal).
pub fn is_valid_semver(version: []const u8) bool {
    if (version.len == 0) return false;
    var core = version;
    var suffix: []const u8 = "";
    if (std.mem.indexOfAny(u8, version, "-+")) |idx| {
        core = version[0..idx];
        suffix = version[idx..];
    }
    var parts = std.mem.splitScalar(u8, core, '.');
    var count: usize = 0;
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        for (part) |ch| {
            if (!std.ascii.isDigit(ch)) return false;
        }
        count += 1;
    }
    if (count < 3 or count > 4) return false;
    if (suffix.len == 0) return true;

    // Validate optional `-prerelease` and/or `+build` identifiers strictly.
    var pre: []const u8 = "";
    var build: []const u8 = "";
    if (suffix[0] == '-') {
        const rest = suffix[1..];
        if (std.mem.indexOfScalar(u8, rest, '+')) |plus| {
            pre = rest[0..plus];
            build = rest[plus + 1 ..];
            if (build.len == 0) return false;
        } else {
            pre = rest;
        }
        if (pre.len == 0) return false;
    } else {
        build = suffix[1..];
        if (build.len == 0) return false;
    }
    for ([_][]const u8{ pre, build }) |section| {
        if (section.len == 0) continue;
        var ids = std.mem.splitScalar(u8, section, '.');
        while (ids.next()) |ident| {
            if (ident.len == 0) return false;
            for (ident) |ch| {
                if (!(std.ascii.isAlphanumeric(ch) or ch == '-')) return false;
            }
        }
    }
    return true;
}

/// Returns the numeric MSI-compatible `MAJOR.MINOR.PATCH` prefix of `version`.
pub fn msi_version_prefix(version: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, version, "-+")) |idx| {
        return version[0..idx];
    }
    return version;
}

fn write_xml_escaped(writer: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |ch| {
        switch (ch) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            '\'' => try writer.writeAll("&apos;"),
            else => try writer.writeByte(ch),
        }
    }
}

/// Generates a valid macOS `Ymir.app/Contents/Info.plist` XML document.
pub fn render_macos_info_plist(allocator: Allocator, version: []const u8) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
        \\  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        \\<plist version="1.0">
        \\<dict>
        \\    <key>CFBundleDevelopmentRegion</key>
        \\    <string>en</string>
        \\    <key>CFBundleDisplayName</key>
        \\    <string>Ymir</string>
        \\    <key>CFBundleExecutable</key>
        \\    <string>ymir-gui</string>
        \\    <key>CFBundleIdentifier</key>
        \\    <string>dev.ymir.gui</string>
        \\    <key>CFBundleInfoDictionaryVersion</key>
        \\    <string>6.0</string>
        \\    <key>CFBundleName</key>
        \\    <string>Ymir</string>
        \\    <key>CFBundlePackageType</key>
        \\    <string>APPL</string>
        \\    <key>CFBundleShortVersionString</key>
        \\    <string>
    ) catch return error.OutOfMemory;
    write_xml_escaped(w, version) catch return error.OutOfMemory;
    w.writeAll(
        \\</string>
        \\    <key>CFBundleVersion</key>
        \\    <string>
    ) catch return error.OutOfMemory;
    write_xml_escaped(w, msi_version_prefix(version)) catch return error.OutOfMemory;
    w.writeAll(
        \\</string>
        \\    <key>LSMinimumSystemVersion</key>
        \\    <string>13.0</string>
        \\    <key>NSHighResolutionCapable</key>
        \\    <true/>
        \\    <key>NSSupportsAutomaticGraphicsSwitching</key>
        \\    <true/>
        \\</dict>
        \\</plist>
        \\
    ) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Generates a valid WiX v4 MSI manifest (`ymir-gui.wxs`) referencing the staged Windows folder.
pub fn render_windows_wix_wxs(
    allocator: Allocator,
    version: []const u8,
    stage_folder_name: []const u8,
) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    const msi_ver = msi_version_prefix(version);

    w.writeAll(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<Wix xmlns="http://wixtoolset.org/schemas/v4/wxs">
        \\  <Package
        \\      Name="Ymir"
        \\      Manufacturer="Ymir"
        \\      Version="
    ) catch return error.OutOfMemory;
    write_xml_escaped(w, msi_ver) catch return error.OutOfMemory;
    w.writeAll(
        \\"
        \\      UpgradeCode="9F4E8A31-6C74-4D1B-8E5A-2B9A5D3E1C42"
        \\      Scope="perMachine">
        \\    <MajorUpgrade DowngradeErrorMessage="A newer version of Ymir is already installed." />
        \\    <MediaTemplate EmbedCab="yes" />
        \\    <StandardDirectory Id="ProgramFiles64Folder">
        \\      <Directory Id="INSTALLFOLDER" Name="Ymir">
        \\        <Component Id="YmirGuiExe" Guid="*">
        \\          <File Id="YmirGuiBinary" Source="
    ) catch return error.OutOfMemory;
    write_xml_escaped(w, stage_folder_name) catch return error.OutOfMemory;
    w.writeAll(
        \\\ymir-gui.exe" KeyPath="yes" />
        \\        </Component>
        \\        <Component Id="YmirDocs" Guid="*">
        \\          <File Id="YmirThirdParty" Source="
    ) catch return error.OutOfMemory;
    write_xml_escaped(w, stage_folder_name) catch return error.OutOfMemory;
    w.writeAll(
        \\\THIRD_PARTY.md" KeyPath="yes" />
        \\          <File Id="YmirLicense" Source="
    ) catch return error.OutOfMemory;
    write_xml_escaped(w, stage_folder_name) catch return error.OutOfMemory;
    w.writeAll(
        \\\LICENSE" />
        \\        </Component>
        \\      </Directory>
        \\    </StandardDirectory>
        \\    <Feature Id="Main" Title="Ymir GUI" Level="1">
        \\      <ComponentRef Id="YmirGuiExe" />
        \\      <ComponentRef Id="YmirDocs" />
        \\    </Feature>
        \\  </Package>
        \\</Wix>
        \\
    ) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Generates a Freedesktop `.desktop` entry for Linux `Ymir.AppDir/ymir.desktop`.
pub fn render_linux_desktop(allocator: Allocator, version: []const u8) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.print(
        \\[Desktop Entry]
        \\Type=Application
        \\Name=Ymir
        \\Comment=Ymir native desktop client
        \\Exec=ymir-gui
        \\Icon=ymir
        \\Categories=Development;IDE;
        \\Terminal=false
        \\StartupWMClass=ymir-gui
        \\X-AppImage-Version={s}
        \\
    , .{version}) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Returns the executable POSIX `AppRun` entrypoint content for Linux `Ymir.AppDir/AppRun`.
pub fn render_linux_apprun() []const u8 {
    return "#!/bin/sh\n" ++
        "HERE=\"$(dirname \"$(readlink -f \"$0\")\")\"\n" ++
        "exec \"$HERE/usr/bin/ymir-gui\" \"$@\"\n";
}

fn append_u16_le(buf: *std.ArrayList(u8), allocator: Allocator, v: u16) Allocator.Error!void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, v, .little);
    try buf.appendSlice(allocator, &bytes);
}

fn append_u32_le(buf: *std.ArrayList(u8), allocator: Allocator, v: u32) Allocator.Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, v, .little);
    try buf.appendSlice(allocator, &bytes);
}

/// Writes a standard stored (method 0) ZIP archive in pure Zig with local headers, CRC32,
/// central directory records, and End of Central Directory (EOCD).
pub fn write_stored_zip(allocator: Allocator, entries: []const ZipEntry) ZipError![]u8 {
    if (entries.len > ZIP_MAX_ENTRIES) return error.TooManyEntries;

    const CentralRecord = struct {
        crc32: u32,
        size: u32,
        local_offset: u32,
        name: []const u8,
        ext_attr: u32,
    };

    var records = try allocator.alloc(CentralRecord, entries.len);
    defer allocator.free(records);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    for (entries, 0..) |entry, idx| {
        if (entry.name.len == 0 or entry.name.len > ZIP_MAX_NAME_BYTES) {
            return error.EntryNameTooLong;
        }
        if (entry.data.len > std.math.maxInt(u32)) return error.EntryTooLarge;
        if (buf.items.len > std.math.maxInt(u32)) return error.ArchiveTooLarge;

        const local_offset: u32 = @intCast(buf.items.len);
        const size: u32 = @intCast(entry.data.len);
        const crc = Crc32.hash(entry.data);
        const name_len: u16 = @intCast(entry.name.len);
        const unix_mode: u32 = if (entry.executable) 0o100755 else 0o100644;

        // Local File Header (30 bytes + name + payload)
        try append_u32_le(&buf, allocator, ZIP_LOCAL_HEADER_SIG);
        try append_u16_le(&buf, allocator, ZIP_VERSION_NEEDED);
        try append_u16_le(&buf, allocator, ZIP_FLAG_UTF8);
        try append_u16_le(&buf, allocator, ZIP_METHOD_STORED);
        try append_u16_le(&buf, allocator, ZIP_DOS_TIME);
        try append_u16_le(&buf, allocator, ZIP_DOS_DATE);
        try append_u32_le(&buf, allocator, crc);
        try append_u32_le(&buf, allocator, size);
        try append_u32_le(&buf, allocator, size);
        try append_u16_le(&buf, allocator, name_len);
        try append_u16_le(&buf, allocator, 0); // extra len
        try buf.appendSlice(allocator, entry.name);
        try buf.appendSlice(allocator, entry.data);

        records[idx] = .{
            .crc32 = crc,
            .size = size,
            .local_offset = local_offset,
            .name = entry.name,
            .ext_attr = unix_mode << 16,
        };
    }

    if (buf.items.len > std.math.maxInt(u32)) return error.ArchiveTooLarge;
    const cd_offset: u32 = @intCast(buf.items.len);

    // Central Directory File Headers (46 bytes + name each)
    for (records) |rec| {
        const name_len: u16 = @intCast(rec.name.len);
        try append_u32_le(&buf, allocator, ZIP_CENTRAL_HEADER_SIG);
        try append_u16_le(&buf, allocator, ZIP_VERSION_MADE_BY_UNIX);
        try append_u16_le(&buf, allocator, ZIP_VERSION_NEEDED);
        try append_u16_le(&buf, allocator, ZIP_FLAG_UTF8);
        try append_u16_le(&buf, allocator, ZIP_METHOD_STORED);
        try append_u16_le(&buf, allocator, ZIP_DOS_TIME);
        try append_u16_le(&buf, allocator, ZIP_DOS_DATE);
        try append_u32_le(&buf, allocator, rec.crc32);
        try append_u32_le(&buf, allocator, rec.size);
        try append_u32_le(&buf, allocator, rec.size);
        try append_u16_le(&buf, allocator, name_len);
        try append_u16_le(&buf, allocator, 0); // extra len
        try append_u16_le(&buf, allocator, 0); // comment len
        try append_u16_le(&buf, allocator, 0); // disk start
        try append_u16_le(&buf, allocator, 0); // internal attr
        try append_u32_le(&buf, allocator, rec.ext_attr);
        try append_u32_le(&buf, allocator, rec.local_offset);
        try buf.appendSlice(allocator, rec.name);
    }

    if (buf.items.len > std.math.maxInt(u32)) return error.ArchiveTooLarge;
    const cd_size: u32 = @intCast(buf.items.len - cd_offset);
    const count: u16 = @intCast(entries.len);

    // End of Central Directory (22 bytes)
    try append_u32_le(&buf, allocator, ZIP_EOCD_SIG);
    try append_u16_le(&buf, allocator, 0); // disk number
    try append_u16_le(&buf, allocator, 0); // disk with central dir
    try append_u16_le(&buf, allocator, count);
    try append_u16_le(&buf, allocator, count);
    try append_u32_le(&buf, allocator, cd_size);
    try append_u32_le(&buf, allocator, cd_offset);
    try append_u16_le(&buf, allocator, 0); // comment len

    return buf.toOwnedSlice(allocator);
}

pub const VerifyZipError = error{
    Truncated,
    BadEocdSignature,
    BadCentralSignature,
    BadLocalSignature,
    CrcMismatch,
    CountMismatch,
};

/// Validates a stored ZIP archive's EOCD, central directory, local headers, and CRC32 checksums.
pub fn verify_stored_zip(bytes: []const u8) VerifyZipError!VerifiedZip {
    if (bytes.len < 22) return error.Truncated;
    const eocd_pos = bytes.len - 22;
    if (std.mem.readInt(u32, bytes[eocd_pos..][0..4], .little) != ZIP_EOCD_SIG) {
        return error.BadEocdSignature;
    }
    const count = std.mem.readInt(u16, bytes[eocd_pos + 10 ..][0..2], .little);
    const cd_size = std.mem.readInt(u32, bytes[eocd_pos + 12 ..][0..4], .little);
    const cd_offset = std.mem.readInt(u32, bytes[eocd_pos + 16 ..][0..4], .little);
    if (@as(usize, cd_offset) + @as(usize, cd_size) != eocd_pos) return error.Truncated;

    var pos: usize = cd_offset;
    var seen: u16 = 0;
    while (pos < eocd_pos) {
        if (pos + 46 > eocd_pos) return error.Truncated;
        if (std.mem.readInt(u32, bytes[pos..][0..4], .little) != ZIP_CENTRAL_HEADER_SIG) {
            return error.BadCentralSignature;
        }
        const crc = std.mem.readInt(u32, bytes[pos + 16 ..][0..4], .little);
        const size = std.mem.readInt(u32, bytes[pos + 20 ..][0..4], .little);
        const name_len = std.mem.readInt(u16, bytes[pos + 28 ..][0..2], .little);
        const extra_len = std.mem.readInt(u16, bytes[pos + 30 ..][0..2], .little);
        const comment_len = std.mem.readInt(u16, bytes[pos + 32 ..][0..2], .little);
        const local_off = std.mem.readInt(u32, bytes[pos + 42 ..][0..4], .little);

        if (@as(usize, local_off) + 30 > cd_offset) return error.Truncated;
        if (std.mem.readInt(u32, bytes[local_off..][0..4], .little) != ZIP_LOCAL_HEADER_SIG) {
            return error.BadLocalSignature;
        }
        const l_name_len = std.mem.readInt(u16, bytes[local_off + 26 ..][0..2], .little);
        const l_extra_len = std.mem.readInt(u16, bytes[local_off + 28 ..][0..2], .little);
        const data_start = @as(usize, local_off) + 30 + l_name_len + l_extra_len;
        if (data_start + size > cd_offset) return error.Truncated;
        const payload = bytes[data_start .. data_start + size];
        if (Crc32.hash(payload) != crc) return error.CrcMismatch;

        pos += 46 + name_len + extra_len + comment_len;
        seen += 1;
    }
    if (seen != count) return error.CountMismatch;
    return .{
        .entry_count = count,
        .central_dir_offset = cd_offset,
        .central_dir_size = cd_size,
    };
}

fn write_octal_field(dst: []u8, value: u64) void {
    @memset(dst, '0');
    dst[dst.len - 1] = 0;
    var v = value;
    var idx: usize = dst.len - 1;
    while (idx > 0) {
        idx -= 1;
        dst[idx] = @intCast('0' + (v & 7));
        v >>= 3;
    }
}

fn split_ustar_path(path: []const u8) TarError!struct { prefix: []const u8, name: []const u8 } {
    if (path.len == 0) return error.PathTooLong;
    if (path.len <= 100) return .{ .prefix = "", .name = path };
    // Split on '/' so prefix <= 155 and name <= 100.
    var split_idx: ?usize = null;
    for (path, 0..) |ch, idx| {
        if (ch == '/' and idx <= 155 and path.len - idx - 1 <= 100 and path.len - idx - 1 > 0) {
            split_idx = idx;
        }
    }
    const idx = split_idx orelse return error.PathTooLong;
    return .{ .prefix = path[0..idx], .name = path[idx + 1 ..] };
}

/// Computes the POSIX ustar 512-byte header checksum (treating bytes 148..156 as ASCII spaces).
pub fn ustar_header_checksum(header: *const [TAR_BLOCK_SIZE]u8) u32 {
    var sum: u32 = 0;
    for (header, 0..) |byte, idx| {
        if (idx >= 148 and idx < 156) {
            sum += ' ';
        } else {
            sum += byte;
        }
    }
    return sum;
}

/// Writes a POSIX ustar `.tar` archive in pure Zig.
pub fn write_ustar_tar(allocator: Allocator, entries: []const TarEntry) TarError![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    for (entries) |entry| {
        if (entry.data.len > 0o77777777777) return error.FileTooLarge;
        const split = try split_ustar_path(entry.name);

        var header: [TAR_BLOCK_SIZE]u8 = @splat(0);
        @memcpy(header[0..split.name.len], split.name);
        write_octal_field(header[100..108], entry.mode & 0o7777);
        write_octal_field(header[108..116], 0);
        write_octal_field(header[116..124], 0);
        const data_size: u64 = if (entry.is_dir) 0 else entry.data.len;
        write_octal_field(header[124..136], data_size);
        write_octal_field(header[136..148], 0);
        @memset(header[148..156], ' ');
        header[156] = if (entry.is_dir) '5' else '0';
        @memcpy(header[257..263], "ustar\x00");
        @memcpy(header[263..265], "00");
        @memcpy(header[265..269], "root");
        @memcpy(header[297..301], "root");
        if (split.prefix.len > 0) {
            @memcpy(header[345 .. 345 + split.prefix.len], split.prefix);
        }

        const checksum = ustar_header_checksum(&header);
        write_octal_field(header[148..155], checksum);
        header[155] = ' ';

        try buf.appendSlice(allocator, &header);
        if (!entry.is_dir and entry.data.len > 0) {
            try buf.appendSlice(allocator, entry.data);
            const rem = entry.data.len % TAR_BLOCK_SIZE;
            if (rem != 0) {
                const pad_len = TAR_BLOCK_SIZE - rem;
                const zeros: [TAR_BLOCK_SIZE]u8 = @splat(0);
                try buf.appendSlice(allocator, zeros[0..pad_len]);
            }
        }
    }

    // Two 512-byte zero blocks mark end-of-archive.
    const trailer: [TAR_BLOCK_SIZE * 2]u8 = @splat(0);
    try buf.appendSlice(allocator, &trailer);
    return buf.toOwnedSlice(allocator);
}

pub const VerifyTarError = error{
    BadAlignment,
    MissingEndBlocks,
    BadMagic,
    BadChecksum,
    BadOctalField,
    TruncatedPayload,
};

fn parse_octal_field(field: []const u8) VerifyTarError!u64 {
    const trimmed = std.mem.trim(u8, field, " \x00");
    if (trimmed.len == 0) return 0;
    var val: u64 = 0;
    for (trimmed) |ch| {
        if (ch < '0' or ch > '7') return error.BadOctalField;
        val = (val << 3) | (ch - '0');
    }
    return val;
}

/// Validates a POSIX ustar `.tar` archive's block alignment, magic, checksums, and trailer.
pub fn verify_ustar_tar(bytes: []const u8) VerifyTarError!VerifiedTar {
    if (bytes.len < TAR_BLOCK_SIZE * 2 or bytes.len % TAR_BLOCK_SIZE != 0) {
        return error.BadAlignment;
    }
    var pos: usize = 0;
    var entry_count: usize = 0;
    var total_payload: usize = 0;

    while (pos + TAR_BLOCK_SIZE <= bytes.len) {
        const block = bytes[pos .. pos + TAR_BLOCK_SIZE];
        var all_zero = true;
        for (block) |b| {
            if (b != 0) {
                all_zero = false;
                break;
            }
        }
        if (all_zero) {
            if (pos + TAR_BLOCK_SIZE * 2 > bytes.len) return error.MissingEndBlocks;
            for (bytes[pos + TAR_BLOCK_SIZE .. pos + TAR_BLOCK_SIZE * 2]) |b| {
                if (b != 0) return error.MissingEndBlocks;
            }
            return .{
                .entry_count = entry_count,
                .total_payload_bytes = total_payload,
            };
        }

        const hdr: *const [TAR_BLOCK_SIZE]u8 = @ptrCast(block.ptr);
        const ustar_magic = [6]u8{ 'u', 's', 't', 'a', 'r', 0 };
        if (!std.mem.eql(u8, hdr[257..263], &ustar_magic)) return error.BadMagic;
        const stored_sum = try parse_octal_field(hdr[148..156]);
        if (stored_sum != ustar_header_checksum(hdr)) return error.BadChecksum;

        const size = try parse_octal_field(hdr[124..136]);
        pos += TAR_BLOCK_SIZE;
        const blocks = (size + TAR_BLOCK_SIZE - 1) / TAR_BLOCK_SIZE;
        const advance = blocks * TAR_BLOCK_SIZE;
        if (pos + advance > bytes.len) return error.TruncatedPayload;
        pos += advance;
        entry_count += 1;
        total_payload += @intCast(size);
    }
    return error.MissingEndBlocks;
}

fn set_executable_if_posix(io: Io, path: []const u8) PackageError!void {
    if (comptime builtin.os.tag == .windows) return;
    var file = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only }) catch
        return error.IoFailed;
    defer file.close(io);
    file.setPermissions(io, .fromMode(0o755)) catch return error.IoFailed;
}

fn read_input_bytes(arena: Allocator, io: Io, path: []const u8) PackageError![]u8 {
    return Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(MAX_STAGE_FILE_BYTES),
    ) catch return error.IoFailed;
}

fn write_output_bytes(io: Io, path: []const u8, data: []const u8) PackageError!void {
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch return error.IoFailed;
}

/// Runs the full staging and archive generation workflow for `options.target_os`.
pub fn package_gui(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    options: Options,
) PackageError!PackageSummary {
    if (!is_valid_semver(options.version)) return error.InvalidVersion;

    const cwd = Io.Dir.cwd();
    cwd.createDirPath(io, options.out_dir) catch return error.IoFailed;

    const bin_bytes = try read_input_bytes(arena, io, options.bin_path);
    const third_party_bytes = try read_input_bytes(arena, io, options.third_party_path);
    const license_bytes = try read_input_bytes(arena, io, options.license_path);

    return switch (options.target_os) {
        .macos => package_macos(
            gpa,
            arena,
            io,
            options,
            bin_bytes,
            third_party_bytes,
            license_bytes,
        ),
        .windows => package_windows(
            arena,
            io,
            options,
            bin_bytes,
            third_party_bytes,
            license_bytes,
        ),
        .linux => package_linux(
            arena,
            io,
            options,
            bin_bytes,
            third_party_bytes,
            license_bytes,
        ),
    };
}

fn package_macos(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    options: Options,
    bin_bytes: []const u8,
    third_party_bytes: []const u8,
    license_bytes: []const u8,
) PackageError!PackageSummary {
    const cwd = Io.Dir.cwd();
    const app_dir = try std.fs.path.join(arena, &.{ options.out_dir, "Ymir.app" });
    const contents_dir = try std.fs.path.join(arena, &.{ app_dir, "Contents" });
    const macos_dir = try std.fs.path.join(arena, &.{ contents_dir, "MacOS" });
    const resources_dir = try std.fs.path.join(arena, &.{ contents_dir, "Resources" });

    cwd.createDirPath(io, macos_dir) catch return error.IoFailed;
    cwd.createDirPath(io, resources_dir) catch return error.IoFailed;

    const plist_path = try std.fs.path.join(arena, &.{ contents_dir, "Info.plist" });
    const plist_xml = try render_macos_info_plist(arena, options.version);
    try write_output_bytes(io, plist_path, plist_xml);

    const bin_dest = try std.fs.path.join(arena, &.{ macos_dir, "ymir-gui" });
    try write_output_bytes(io, bin_dest, bin_bytes);
    try set_executable_if_posix(io, bin_dest);

    const tp_dest = try std.fs.path.join(arena, &.{ resources_dir, "THIRD_PARTY.md" });
    const lic_dest = try std.fs.path.join(arena, &.{ resources_dir, "LICENSE" });
    try write_output_bytes(io, tp_dest, third_party_bytes);
    try write_output_bytes(io, lic_dest, license_bytes);

    var dmg_path: ?[]const u8 = null;
    if (options.dmg) {
        if (comptime builtin.os.tag != .macos) return error.DmgRequiresMacos;
        const dmg_name = try std.fmt.allocPrint(
            arena,
            "ymir-gui-{s}-macos.dmg",
            .{options.version},
        );
        const dest_dmg = try std.fs.path.join(arena, &.{ options.out_dir, dmg_name });
        var iso = safe_root.IsolatedRoot.create(gpa, io) catch return error.HdiutilFailed;
        defer iso.deinit(gpa, io);
        const result = safe_root.run_isolated(gpa, io, iso.env(), .{
            .argv = &.{
                "/usr/bin/hdiutil",
                "create",
                "-volname",
                "Ymir",
                "-srcfolder",
                app_dir,
                "-ov",
                "-format",
                "UDZO",
                dest_dmg,
            },
        }) catch return error.HdiutilFailed;
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        switch (result.term) {
            .exited => |code| if (code != 0) return error.HdiutilFailed,
            else => return error.HdiutilFailed,
        }
        dmg_path = dest_dmg;
    }

    return .{
        .target_os = .macos,
        .primary_format = .app_bundle,
        .secondary_format = if (dmg_path != null) .dmg else null,
        .staged_path = app_dir,
        .archive_path = dmg_path,
        .manifest_path = plist_path,
    };
}

fn package_windows(
    arena: Allocator,
    io: Io,
    options: Options,
    bin_bytes: []const u8,
    third_party_bytes: []const u8,
    license_bytes: []const u8,
) PackageError!PackageSummary {
    const cwd = Io.Dir.cwd();
    const folder_name = try std.fmt.allocPrint(
        arena,
        "ymir-gui-{s}-windows-x64",
        .{options.version},
    );
    const stage_dir = try std.fs.path.join(arena, &.{ options.out_dir, folder_name });
    cwd.createDirPath(io, stage_dir) catch return error.IoFailed;

    const exe_dest = try std.fs.path.join(arena, &.{ stage_dir, "ymir-gui.exe" });
    const tp_dest = try std.fs.path.join(arena, &.{ stage_dir, "THIRD_PARTY.md" });
    const lic_dest = try std.fs.path.join(arena, &.{ stage_dir, "LICENSE" });
    try write_output_bytes(io, exe_dest, bin_bytes);
    try write_output_bytes(io, tp_dest, third_party_bytes);
    try write_output_bytes(io, lic_dest, license_bytes);

    const wxs_path = try std.fs.path.join(arena, &.{ options.out_dir, "ymir-gui.wxs" });
    const wxs_xml = try render_windows_wix_wxs(arena, options.version, folder_name);
    try write_output_bytes(io, wxs_path, wxs_xml);

    const zip_entries = [_]ZipEntry{
        .{
            .name = try std.fmt.allocPrint(arena, "{s}/LICENSE", .{folder_name}),
            .data = license_bytes,
            .executable = false,
        },
        .{
            .name = try std.fmt.allocPrint(arena, "{s}/THIRD_PARTY.md", .{folder_name}),
            .data = third_party_bytes,
            .executable = false,
        },
        .{
            .name = try std.fmt.allocPrint(arena, "{s}/ymir-gui.exe", .{folder_name}),
            .data = bin_bytes,
            .executable = true,
        },
    };
    const zip_bytes = try write_stored_zip(arena, &zip_entries);
    const zip_name = try std.fmt.allocPrint(arena, "{s}.zip", .{folder_name});
    const zip_path = try std.fs.path.join(arena, &.{ options.out_dir, zip_name });
    try write_output_bytes(io, zip_path, zip_bytes);

    return .{
        .target_os = .windows,
        .primary_format = .zip,
        .secondary_format = .wix_wxs,
        .staged_path = stage_dir,
        .archive_path = zip_path,
        .manifest_path = wxs_path,
    };
}

fn package_linux(
    arena: Allocator,
    io: Io,
    options: Options,
    bin_bytes: []const u8,
    third_party_bytes: []const u8,
    license_bytes: []const u8,
) PackageError!PackageSummary {
    const cwd = Io.Dir.cwd();
    const appdir = try std.fs.path.join(arena, &.{ options.out_dir, "Ymir.AppDir" });
    const usr_bin = try std.fs.path.join(arena, &.{ appdir, "usr", "bin" });
    const usr_doc = try std.fs.path.join(arena, &.{ appdir, "usr", "share", "doc", "ymir" });
    cwd.createDirPath(io, usr_bin) catch return error.IoFailed;
    cwd.createDirPath(io, usr_doc) catch return error.IoFailed;

    const apprun_bytes = render_linux_apprun();
    const apprun_dest = try std.fs.path.join(arena, &.{ appdir, "AppRun" });
    try write_output_bytes(io, apprun_dest, apprun_bytes);
    try set_executable_if_posix(io, apprun_dest);

    const desktop_bytes = try render_linux_desktop(arena, options.version);
    const desktop_dest = try std.fs.path.join(arena, &.{ appdir, "ymir.desktop" });
    try write_output_bytes(io, desktop_dest, desktop_bytes);

    const bin_dest = try std.fs.path.join(arena, &.{ usr_bin, "ymir-gui" });
    try write_output_bytes(io, bin_dest, bin_bytes);
    try set_executable_if_posix(io, bin_dest);

    const tp_dest = try std.fs.path.join(arena, &.{ usr_doc, "THIRD_PARTY.md" });
    const lic_dest = try std.fs.path.join(arena, &.{ usr_doc, "LICENSE" });
    try write_output_bytes(io, tp_dest, third_party_bytes);
    try write_output_bytes(io, lic_dest, license_bytes);

    const tar_entries = [_]TarEntry{
        .{ .name = "Ymir.AppDir/", .data = "", .mode = 0o755, .is_dir = true },
        .{ .name = "Ymir.AppDir/AppRun", .data = apprun_bytes, .mode = 0o755 },
        .{ .name = "Ymir.AppDir/ymir.desktop", .data = desktop_bytes, .mode = 0o644 },
        .{ .name = "Ymir.AppDir/usr/", .data = "", .mode = 0o755, .is_dir = true },
        .{ .name = "Ymir.AppDir/usr/bin/", .data = "", .mode = 0o755, .is_dir = true },
        .{ .name = "Ymir.AppDir/usr/bin/ymir-gui", .data = bin_bytes, .mode = 0o755 },
        .{ .name = "Ymir.AppDir/usr/share/", .data = "", .mode = 0o755, .is_dir = true },
        .{ .name = "Ymir.AppDir/usr/share/doc/", .data = "", .mode = 0o755, .is_dir = true },
        .{ .name = "Ymir.AppDir/usr/share/doc/ymir/", .data = "", .mode = 0o755, .is_dir = true },
        .{
            .name = "Ymir.AppDir/usr/share/doc/ymir/THIRD_PARTY.md",
            .data = third_party_bytes,
            .mode = 0o644,
        },
        .{
            .name = "Ymir.AppDir/usr/share/doc/ymir/LICENSE",
            .data = license_bytes,
            .mode = 0o644,
        },
    };
    const tar_bytes = try write_ustar_tar(arena, &tar_entries);
    const tar_name = try std.fmt.allocPrint(
        arena,
        "ymir-gui-{s}-linux-x64.tar",
        .{options.version},
    );
    const tar_path = try std.fs.path.join(arena, &.{ options.out_dir, tar_name });
    try write_output_bytes(io, tar_path, tar_bytes);

    return .{
        .target_os = .linux,
        .primary_format = .appdir,
        .secondary_format = .tarball,
        .staged_path = appdir,
        .archive_path = tar_path,
        .manifest_path = desktop_dest,
    };
}

// ---------------------------------------------------------------------------
// Tests (`zig build test_tools` and `zig build check`)
// ---------------------------------------------------------------------------

test "package_gui: Info.plist XML, .desktop, and WiX v4 .wxs generation" {
    const alloc = std.testing.allocator;

    const plist = try render_macos_info_plist(alloc, "0.2.1");
    defer alloc.free(plist);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<string>dev.ymir.gui</string>") != null);
    try std.testing.expect(
        std.mem.indexOf(u8, plist, "<key>NSHighResolutionCapable</key>") != null,
    );
    try std.testing.expect(
        std.mem.indexOf(u8, plist, "<key>NSSupportsAutomaticGraphicsSwitching</key>") != null,
    );
    const ver_xml = "<key>CFBundleShortVersionString</key>\n    <string>0.2.1</string>";
    try std.testing.expect(std.mem.indexOf(u8, plist, ver_xml) != null);

    const desktop = try render_linux_desktop(alloc, "0.2.1");
    defer alloc.free(desktop);
    try std.testing.expect(std.mem.indexOf(u8, desktop, "[Desktop Entry]") != null);
    try std.testing.expect(std.mem.indexOf(u8, desktop, "Exec=ymir-gui") != null);
    try std.testing.expect(std.mem.indexOf(u8, desktop, "X-AppImage-Version=0.2.1") != null);

    const wxs = try render_windows_wix_wxs(
        alloc,
        "0.2.1-beta.1",
        "ymir-gui-0.2.1-beta.1-windows-x64",
    );
    defer alloc.free(wxs);
    try std.testing.expect(
        std.mem.indexOf(u8, wxs, "http://wixtoolset.org/schemas/v4/wxs") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, wxs, "Version=\"0.2.1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, wxs, "ymir-gui.exe") != null);
    try std.testing.expect(std.mem.indexOf(u8, wxs, "THIRD_PARTY.md") != null);
}

test "package_gui: pure-Zig stored ZIP header, CRC32, central directory, and EOCD" {
    const alloc = std.testing.allocator;
    const entries = [_]ZipEntry{
        .{ .name = "pkg/hello.txt", .data = "Hello Ymir!", .executable = false },
        .{ .name = "pkg/ymir-gui.exe", .data = "MZ\x90\x00\x03\x00", .executable = true },
    };
    const zip_bytes = try write_stored_zip(alloc, &entries);
    defer alloc.free(zip_bytes);

    const verified = try verify_stored_zip(zip_bytes);
    try std.testing.expectEqual(@as(u16, 2), verified.entry_count);
    try std.testing.expect(verified.central_dir_size > 0);
    try std.testing.expect(verified.central_dir_offset > 0);

    // Corrupting a payload byte must fail CRC32 validation.
    const corrupt = try alloc.dupe(u8, zip_bytes);
    defer alloc.free(corrupt);
    corrupt[30 + entries[0].name.len] ^= 0xFF;
    try std.testing.expectError(error.CrcMismatch, verify_stored_zip(corrupt));
}

test "package_gui: pure-Zig POSIX ustar tar header checksum and trailer validation" {
    const alloc = std.testing.allocator;
    const entries = [_]TarEntry{
        .{ .name = "Ymir.AppDir/", .data = "", .mode = 0o755, .is_dir = true },
        .{ .name = "Ymir.AppDir/AppRun", .data = "#!/bin/sh\necho hi\n", .mode = 0o755 },
        .{ .name = "Ymir.AppDir/usr/bin/ymir-gui", .data = "ELF_STUB_DATA", .mode = 0o755 },
    };
    const tar_bytes = try write_ustar_tar(alloc, &entries);
    defer alloc.free(tar_bytes);

    try std.testing.expectEqual(@as(usize, 0), tar_bytes.len % TAR_BLOCK_SIZE);
    const verified = try verify_ustar_tar(tar_bytes);
    try std.testing.expectEqual(@as(usize, 3), verified.entry_count);
    try std.testing.expectEqual(
        entries[1].data.len + entries[2].data.len,
        verified.total_payload_bytes,
    );

    // Flipping a header byte must fail ustar checksum validation.
    const corrupt = try alloc.dupe(u8, tar_bytes);
    defer alloc.free(corrupt);
    corrupt[0] ^= 0x01;
    try std.testing.expectError(error.BadChecksum, verify_ustar_tar(corrupt));
}

test "package_gui: end-to-end staging for macOS, Windows, and Linux in tmpDir" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    try tmp.dir.writeFile(io, .{ .sub_path = "fake-gui-bin", .data = "FAKE_GUI_BINARY" });
    try tmp.dir.writeFile(io, .{ .sub_path = "THIRD_PARTY.md", .data = "# Third Party\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "LICENSE", .data = "MIT License\n" });

    const bin_path = try std.fs.path.join(arena, &.{ root, "fake-gui-bin" });
    const tp_path = try std.fs.path.join(arena, &.{ root, "THIRD_PARTY.md" });
    const lic_path = try std.fs.path.join(arena, &.{ root, "LICENSE" });

    // 1. macOS app_bundle
    const mac_out = try std.fs.path.join(arena, &.{ root, "out-macos" });
    const mac_sum = try package_gui(gpa, arena, io, .{
        .target_os = .macos,
        .bin_path = bin_path,
        .out_dir = mac_out,
        .version = "0.1.0",
        .third_party_path = tp_path,
        .license_path = lic_path,
    });
    try std.testing.expectEqual(Format.app_bundle, mac_sum.primary_format);
    const plist_bytes = try Io.Dir.cwd().readFileAlloc(
        io,
        mac_sum.manifest_path.?,
        arena,
        .limited(64 * 1024),
    );
    try std.testing.expect(std.mem.indexOf(u8, plist_bytes, "dev.ymir.gui") != null);

    // 2. Windows zip + wix_wxs
    const win_out = try std.fs.path.join(arena, &.{ root, "out-windows" });
    const win_sum = try package_gui(gpa, arena, io, .{
        .target_os = .windows,
        .bin_path = bin_path,
        .out_dir = win_out,
        .version = "0.1.0",
        .third_party_path = tp_path,
        .license_path = lic_path,
    });
    try std.testing.expectEqual(Format.zip, win_sum.primary_format);
    try std.testing.expectEqual(Format.wix_wxs, win_sum.secondary_format.?);
    const win_zip = try Io.Dir.cwd().readFileAlloc(
        io,
        win_sum.archive_path.?,
        arena,
        .limited(64 * 1024),
    );
    const verified_zip = try verify_stored_zip(win_zip);
    try std.testing.expectEqual(@as(u16, 3), verified_zip.entry_count);

    // 3. Linux appdir + tarball
    const lin_out = try std.fs.path.join(arena, &.{ root, "out-linux" });
    const lin_sum = try package_gui(gpa, arena, io, .{
        .target_os = .linux,
        .bin_path = bin_path,
        .out_dir = lin_out,
        .version = "0.1.0",
        .third_party_path = tp_path,
        .license_path = lic_path,
    });
    try std.testing.expectEqual(Format.appdir, lin_sum.primary_format);
    try std.testing.expectEqual(Format.tarball, lin_sum.secondary_format.?);
    const lin_tar = try Io.Dir.cwd().readFileAlloc(
        io,
        lin_sum.archive_path.?,
        arena,
        .limited(64 * 1024),
    );
    const verified_tar = try verify_ustar_tar(lin_tar);
    try std.testing.expectEqual(@as(usize, 11), verified_tar.entry_count);
}

test "package_gui: CLI argument parsing validates required options and --dmg target" {
    var why: []const u8 = "";
    const parsed = try parse_args(&.{
        "--os",
        "macos",
        "--bin",
        "zig-out/bin/ymir-gui",
        "--out",
        "/tmp/pkg",
        "--version",
        "0.1.0",
        "--dmg",
    }, &why);
    try std.testing.expectEqual(TargetOs.macos, parsed.target_os);
    try std.testing.expect(parsed.dmg);
    try std.testing.expectEqualStrings("0.1.0", parsed.version);

    try std.testing.expectError(
        error.Usage,
        parse_args(&.{
            "--os",
            "linux",
            "--bin",
            "a",
            "--out",
            "b",
            "--version",
            "0.1.0",
            "--dmg",
        }, &why),
    );
}
test "package_gui: is_valid_semver rejects path traversal and invalid suffixes" {
    try std.testing.expect(is_valid_semver("0.1.0"));
    try std.testing.expect(is_valid_semver("1.2.3-rc.1+build.42"));
    try std.testing.expect(is_valid_semver("1.2.3+20261218"));
    try std.testing.expect(!is_valid_semver("1.0.0-x/../../.."));
    try std.testing.expect(!is_valid_semver("1.0.0-a\\b"));
    try std.testing.expect(!is_valid_semver("1.0.0-a..b"));
    try std.testing.expect(!is_valid_semver("1.0.0-"));
    try std.testing.expect(!is_valid_semver("1.0.0+"));
    try std.testing.expect(!is_valid_semver("1.0.0-.rc"));
}
