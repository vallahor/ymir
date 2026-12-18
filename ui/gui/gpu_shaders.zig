//! Fragment shader formats of the GPU shape pipeline on each OS.
//!
//! The SDF fragment shader has one source per backend: `sdf.metal` (MSL source, compiled by
//! the Metal driver), `sdf.frag.glsl` (Vulkan GLSL 450, compiled to SPIR-V) and `sdf.frag.hlsl`
//! (SM 6.0, compiled to DXIL). `tools/compile_shaders.zig` checks that the three sources agree
//! and makes the SPIR-V and DXIL bytecode. A format is usable when its code is embedded and
//! passes its container check; the renderer requests the first usable format that the OS
//! prefers, and `GpuShapes.init` selects the first one that the GPU device also accepts.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("sdl");

/// The shader formats that the SDF pipeline can load.
pub const ShaderFormat = enum {
    msl,
    spirv,
    dxil,

    /// The `SDL_GPU_SHADERFORMAT_*` bit (SDL_gpu.h).
    pub fn sdl_flag(format: ShaderFormat) c.SDL_GPUShaderFormat {
        return switch (format) {
            .msl => FORMAT_MSL,
            .spirv => FORMAT_SPIRV,
            .dxil => FORMAT_DXIL,
        };
    }

    /// The shader entry point: SPIRV-Cross names the MSL function `main0`.
    pub fn entrypoint(format: ShaderFormat) [:0]const u8 {
        return switch (format) {
            .msl => "main0",
            .spirv, .dxil => "main",
        };
    }

    /// The boolean renderer-create property that asks SDL for a GPU device with this format.
    pub fn renderer_property(format: ShaderFormat) [:0]const u8 {
        return switch (format) {
            .msl => "SDL.renderer.create.gpu.shaders_msl",
            .spirv => "SDL.renderer.create.gpu.shaders_spirv",
            .dxil => "SDL.renderer.create.gpu.shaders_dxil",
        };
    }
};

pub const FORMAT_SPIRV: c.SDL_GPUShaderFormat = 1 << 1;
pub const FORMAT_DXIL: c.SDL_GPUShaderFormat = 1 << 3;
pub const FORMAT_MSL: c.SDL_GPUShaderFormat = 1 << 4;

/// The MSL source; the Metal driver compiles it when the shader is created.
pub const MSL_SOURCE: []const u8 = @embedFile("sdf.metal");
/// SPIR-V of `sdf.frag.glsl`. Null until the build embeds the output of
/// `tools/compile_shaders.zig --compile`; the GPU path is then not used on Vulkan.
pub const SPIRV_BYTECODE: ?[]const u8 = null;
/// DXIL of `sdf.frag.hlsl`. Null until the build embeds the output of
/// `tools/compile_shaders.zig --compile`; the GPU path is then not used on Direct3D 12.
pub const DXIL_BYTECODE: ?[]const u8 = null;

/// The checked shader code of `format`, or null when it is not embedded or not valid.
pub fn bytecode(format: ShaderFormat) ?[]const u8 {
    return switch (format) {
        .msl => MSL_SOURCE,
        .spirv => checked(SPIRV_BYTECODE, .spirv),
        .dxil => checked(DXIL_BYTECODE, .dxil),
    };
}

fn checked(code: ?[]const u8, format: ShaderFormat) ?[]const u8 {
    const bytes = code orelse return null;
    switch (format) {
        .msl => return bytes,
        .spirv => validate_spirv(bytes) catch |err| {
            std.log.scoped(.gpu_shaders).info("embedded SPIR-V rejected: {t}", .{err});
            return null;
        },
        .dxil => validate_dxil(bytes) catch |err| {
            std.log.scoped(.gpu_shaders).info("embedded DXIL rejected: {t}", .{err});
            return null;
        },
    }
    return bytes;
}

/// The `SDL_GPU_SHADERFORMAT_*` bits of every format with usable code in this build.
pub fn available_formats() c.SDL_GPUShaderFormat {
    var bits: c.SDL_GPUShaderFormat = 0;
    for (std.enums.values(ShaderFormat)) |format| {
        if (bytecode(format) != null) bits |= format.sdl_flag();
    }
    return bits;
}

/// The formats that `os` tries, best first.
pub fn preference(os: std.Target.Os.Tag) []const ShaderFormat {
    return switch (os) {
        .macos, .ios, .tvos, .visionos => &.{.msl},
        .windows => &.{ .dxil, .spirv },
        else => &.{.spirv},
    };
}

/// The format that the renderer requests on `os` before a device exists: the first preferred
/// format with code in `available`, or null (use the 2D renderer).
pub fn requested_format(
    os: std.Target.Os.Tag,
    available: c.SDL_GPUShaderFormat,
) ?ShaderFormat {
    for (preference(os)) |format| {
        if (available & format.sdl_flag() != 0) return format;
    }
    return null;
}

/// The format that the pipeline loads: the first preferred format on `os` that the device
/// accepts (`SDL_GetGPUShaderFormats`) and that has code in `available`.
pub fn select_shader_format(
    os: std.Target.Os.Tag,
    device_formats: c.SDL_GPUShaderFormat,
    available: c.SDL_GPUShaderFormat,
) ?ShaderFormat {
    return requested_format(os, device_formats & available);
}

/// The fragment shader create info of the SDF pipeline: one sampler and one storage buffer.
pub fn fragment_create_info(format: ShaderFormat, code: []const u8) c.SDL_GPUShaderCreateInfo {
    std.debug.assert(code.len > 0);
    return .{
        .code_size = code.len,
        .code = code.ptr,
        .entrypoint = format.entrypoint().ptr,
        .format = format.sdl_flag(),
        .stage = c.SDL_GPU_SHADERSTAGE_FRAGMENT,
        .num_samplers = 1,
        .num_storage_buffers = 1,
    };
}

pub const SPIRV_MAGIC: u32 = 0x07230203;
/// Words in a SPIR-V module header: magic, version, generator, bound, schema.
pub const SPIRV_HEADER_WORDS = 5;

pub const SpirvError = error{ TooShort, Unaligned, BadMagic, BadVersion, BadBound, BadSchema };

/// Checks the SPIR-V module header: little-endian words, magic, version 1.x, a nonzero id
/// bound and a zero schema.
pub fn validate_spirv(code: []const u8) SpirvError!void {
    if (code.len < SPIRV_HEADER_WORDS * 4) return error.TooShort;
    if (code.len % 4 != 0) return error.Unaligned;
    if (word_le(code, 0) != SPIRV_MAGIC) return error.BadMagic;
    const version = word_le(code, 1);
    const major = (version >> 16) & 0xff;
    const minor = (version >> 8) & 0xff;
    if (major != 1 or minor > 6 or version & 0xff0000ff != 0) return error.BadVersion;
    if (word_le(code, 3) == 0) return error.BadBound;
    if (word_le(code, 4) != 0) return error.BadSchema;
}

fn word_le(code: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, code[index * 4 ..][0..4], .little);
}

/// Bytes of the DXBC container header: magic, digest, version, size and part count.
pub const DXBC_HEADER_BYTES = 32;
/// The most parts that a DXIL container from dxc holds is about ten; more is not valid input.
pub const DXBC_PARTS_MAX = 64;

pub const DxilError = error{
    TooShort,
    BadMagic,
    BadVersion,
    SizeMismatch,
    BadPartCount,
    BadPart,
    MissingDxil,
};

/// Checks the DXBC container that holds DXIL: magic, version 1.0, total size, part table
/// bounds and one `DXIL` program part.
pub fn validate_dxil(code: []const u8) DxilError!void {
    if (code.len < DXBC_HEADER_BYTES) return error.TooShort;
    if (!std.mem.eql(u8, code[0..4], "DXBC")) return error.BadMagic;
    const major = std.mem.readInt(u16, code[20..22], .little);
    const minor = std.mem.readInt(u16, code[22..24], .little);
    if (major != 1 or minor != 0) return error.BadVersion;
    const size = std.mem.readInt(u32, code[24..28], .little);
    if (size != code.len) return error.SizeMismatch;
    const part_count = std.mem.readInt(u32, code[28..32], .little);
    if (part_count == 0 or part_count > DXBC_PARTS_MAX) return error.BadPartCount;
    if (DXBC_HEADER_BYTES + 4 * part_count > code.len) return error.BadPartCount;
    var program = false;
    for (0..part_count) |index| {
        const at = DXBC_HEADER_BYTES + 4 * index;
        const offset: usize = std.mem.readInt(u32, code[at..][0..4], .little);
        if (offset + 8 > code.len) return error.BadPart;
        const part_size: usize = std.mem.readInt(u32, code[offset + 4 ..][0..4], .little);
        if (part_size > code.len - offset - 8) return error.BadPart;
        if (std.mem.eql(u8, code[offset..][0..4], "DXIL")) program = true;
    }
    if (!program) return error.MissingDxil;
}

const testing = std.testing;

fn test_spirv() [SPIRV_HEADER_WORDS * 4]u8 {
    var bytes: [SPIRV_HEADER_WORDS * 4]u8 = undefined;
    const words = [SPIRV_HEADER_WORDS]u32{ SPIRV_MAGIC, 0x00010000, 0, 12, 0 };
    for (words, 0..) |word, index| {
        std.mem.writeInt(u32, bytes[index * 4 ..][0..4], word, .little);
    }
    return bytes;
}

fn test_dxil() [DXBC_HEADER_BYTES + 4 + 8 + 4]u8 {
    var bytes: [DXBC_HEADER_BYTES + 4 + 8 + 4]u8 = @splat(0);
    @memcpy(bytes[0..4], "DXBC");
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 0, .little);
    std.mem.writeInt(u32, bytes[24..28], bytes.len, .little);
    std.mem.writeInt(u32, bytes[28..32], 1, .little);
    std.mem.writeInt(u32, bytes[32..36], 36, .little);
    @memcpy(bytes[36..40], "DXIL");
    std.mem.writeInt(u32, bytes[40..44], 4, .little);
    return bytes;
}

test "gpu shaders: SPIR-V header check accepts a module and rejects damage" {
    const good = test_spirv();
    try validate_spirv(&good);
    try testing.expectError(error.TooShort, validate_spirv(good[0..16]));
    var long: [24]u8 = @splat(0);
    @memcpy(long[0..20], &good);
    try testing.expectError(error.Unaligned, validate_spirv(long[0..22]));
    var swapped = good;
    std.mem.writeInt(u32, swapped[0..4], @byteSwap(SPIRV_MAGIC), .little);
    try testing.expectError(error.BadMagic, validate_spirv(&swapped));
    var version = good;
    std.mem.writeInt(u32, version[4..8], 0x00020000, .little);
    try testing.expectError(error.BadVersion, validate_spirv(&version));
    var bound = good;
    std.mem.writeInt(u32, bound[12..16], 0, .little);
    try testing.expectError(error.BadBound, validate_spirv(&bound));
}

test "gpu shaders: DXIL container check accepts a container and rejects damage" {
    const good = test_dxil();
    try validate_dxil(&good);
    try testing.expectError(error.TooShort, validate_dxil(good[0..16]));
    var magic = good;
    @memcpy(magic[0..4], "DXBX");
    try testing.expectError(error.BadMagic, validate_dxil(&magic));
    try testing.expectError(error.SizeMismatch, validate_dxil(good[0 .. good.len - 4]));
    var version = good;
    std.mem.writeInt(u16, version[20..22], 2, .little);
    try testing.expectError(error.BadVersion, validate_dxil(&version));
    var parts = good;
    std.mem.writeInt(u32, parts[28..32], 0, .little);
    try testing.expectError(error.BadPartCount, validate_dxil(&parts));
    var offset = good;
    std.mem.writeInt(u32, offset[32..36], 1000, .little);
    try testing.expectError(error.BadPart, validate_dxil(&offset));
    var part_size = good;
    std.mem.writeInt(u32, part_size[40..44], 5, .little);
    try testing.expectError(error.BadPart, validate_dxil(&part_size));
    var program = good;
    @memcpy(program[36..40], "ILDB");
    try testing.expectError(error.MissingDxil, validate_dxil(&program));
}

test "gpu shaders: format selection follows the OS, the device and the embedded code" {
    const all = FORMAT_MSL | FORMAT_SPIRV | FORMAT_DXIL;
    try testing.expectEqual(ShaderFormat.msl, select_shader_format(.macos, FORMAT_MSL, all));
    try testing.expectEqual(null, select_shader_format(.macos, FORMAT_SPIRV, all));
    try testing.expectEqual(null, select_shader_format(.macos, FORMAT_MSL, FORMAT_SPIRV));
    try testing.expectEqual(ShaderFormat.dxil, select_shader_format(.windows, all, all));
    try testing.expectEqual(
        ShaderFormat.spirv,
        select_shader_format(.windows, FORMAT_SPIRV | FORMAT_DXIL, FORMAT_SPIRV),
    );
    try testing.expectEqual(null, select_shader_format(.windows, FORMAT_MSL, all));
    try testing.expectEqual(ShaderFormat.spirv, select_shader_format(.linux, all, all));
    try testing.expectEqual(null, select_shader_format(.linux, FORMAT_SPIRV, FORMAT_MSL));
    try testing.expectEqual(null, select_shader_format(.linux, FORMAT_DXIL, all));
    try testing.expectEqual(ShaderFormat.msl, requested_format(.macos, available_formats()));
    try testing.expectEqual(null, requested_format(.linux, FORMAT_MSL));
}

test "gpu shaders: create info carries the format, entry point and bindings" {
    const msl = fragment_create_info(.msl, MSL_SOURCE);
    try testing.expectEqual(FORMAT_MSL, msl.format);
    try testing.expectEqualStrings("main0", std.mem.span(msl.entrypoint));
    try testing.expectEqual(MSL_SOURCE.len, msl.code_size);
    try testing.expectEqual(1, msl.num_samplers);
    try testing.expectEqual(1, msl.num_storage_buffers);
    try testing.expectEqual(0, msl.num_uniform_buffers);
    const spirv_code = test_spirv();
    const spirv = fragment_create_info(.spirv, &spirv_code);
    try testing.expectEqual(FORMAT_SPIRV, spirv.format);
    try testing.expectEqualStrings("main", std.mem.span(spirv.entrypoint));
    const dxil_code = test_dxil();
    const dxil = fragment_create_info(.dxil, &dxil_code);
    try testing.expectEqual(FORMAT_DXIL, dxil.format);
    try testing.expectEqualStrings("main", std.mem.span(dxil.entrypoint));
    try testing.expect(available_formats() & FORMAT_MSL != 0);
    try testing.expect(std.mem.find(u8, MSL_SOURCE, "OP_GLYPH = 3") != null);
}
