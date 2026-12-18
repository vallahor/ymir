//! Checks the SDF fragment shader sources of the GPU shape pipeline and compiles their SPIR-V
//! and DXIL forms.
//!
//! `--check` (the default) verifies that `sdf.metal`, `sdf.frag.glsl` and `sdf.frag.hlsl`
//! define the `OP_*`, `SH_*` and `FILL_*` values of the enums in `gpu_shapes.zig`, that each
//! declares the 80-byte `Cmd` fields in the order and at the offsets of the Zig `Cmd`, and that
//! a compiled `.spv` or `.dxil` file next to them is a valid container. `--compile` also runs
//! `glslc` (or `glslangValidator`) and `dxc` from PATH and checks what they write; a compiler
//! that is not in PATH is reported and skipped.
//!
//! Usage: compile_shaders [--check | --compile] [--root DIR]

const std = @import("std");
const Io = std.Io;
const Writer = std.Io.Writer;

const Mode = enum { check, compile };
const Language = enum { msl, glsl, hlsl };
const Format = enum { spirv, dxil };

const Source = struct { language: Language, path: []const u8 };
const SOURCES = [_]Source{
    .{ .language = .msl, .path = "ui/gui/sdf.metal" },
    .{ .language = .glsl, .path = "ui/gui/sdf.frag.glsl" },
    .{ .language = .hlsl, .path = "ui/gui/sdf.frag.hlsl" },
};
const ZIG_PATH = "ui/gui/gpu_shapes.zig";
const SPIRV_PATH = "ui/gui/sdf.frag.spv";
const DXIL_PATH = "ui/gui/sdf.frag.dxil";

const SOURCE_BYTES_MAX = 1 << 20;
const OUTPUT_BYTES_MAX = 1 << 20;
const CONSTANTS_MAX = 64;
const FIELDS_MAX = 32;
const COMPILE_TIMEOUT_SECONDS = 120;
const CMD_BYTES = 80;

const Field = struct { name: []const u8, offset: u32 };

/// The Zig `Cmd` of `gpu_shapes.zig`: fields and byte offsets.
const ZIG_FIELDS = [_]Field{
    .{ .name = "geo", .offset = 0 },    .{ .name = "ext", .offset = 16 },
    .{ .name = "aux", .offset = 32 },   .{ .name = "c0", .offset = 48 },
    .{ .name = "c1", .offset = 52 },    .{ .name = "stroke", .offset = 56 },
    .{ .name = "blur", .offset = 60 },  .{ .name = "param", .offset = 64 },
    .{ .name = "radii", .offset = 68 }, .{ .name = "op", .offset = 72 },
    .{ .name = "shape", .offset = 73 }, .{ .name = "fill", .offset = 74 },
    .{ .name = "flags", .offset = 75 }, .{ .name = "first", .offset = 76 },
    .{ .name = "count", .offset = 78 },
};

/// The MSL `Cmd`: `uchar4 kind` holds op, shape, fill and flags.
const MSL_FIELDS = [_][]const u8{
    "geo", "ext", "aux", "c0", "c1", "stroke", "blur", "param", "radii", "kind", "first", "count",
};

/// The GLSL and HLSL `Cmd`: 32-bit words, `kind` packs op, shape, fill and flags and `range`
/// packs first and count. Each field states its offset in an `// offset N` comment.
const PACKED_FIELDS = [_]Field{
    .{ .name = "geo", .offset = 0 },    .{ .name = "ext", .offset = 16 },
    .{ .name = "aux", .offset = 32 },   .{ .name = "c0", .offset = 48 },
    .{ .name = "c1", .offset = 52 },    .{ .name = "stroke", .offset = 56 },
    .{ .name = "blur", .offset = 60 },  .{ .name = "param", .offset = 64 },
    .{ .name = "radii", .offset = 68 }, .{ .name = "kind", .offset = 72 },
    .{ .name = "range", .offset = 76 },
};

const EnumPrefix = struct { decl: []const u8, prefix: []const u8 };
const ENUM_PREFIXES = [_]EnumPrefix{
    .{ .decl = "pub const Op = enum(u8) {", .prefix = "OP_" },
    .{ .decl = "pub const ShapeKind = enum(u8) {", .prefix = "SH_" },
    .{ .decl = "pub const FillKind = enum(u8) {", .prefix = "FILL_" },
};

/// Zig enum members with no shader constant: a group child draws only through its group.
const ZIG_ONLY = [_]struct { prefix: []const u8, name: []const u8 }{
    .{ .prefix = "OP_", .name = "child" },
};

const ParseError = error{
    TooManyConstants,
    TooManyFields,
    BadConstant,
    BadField,
    MissingEnum,
    MissingStruct,
};

const Constant = struct { prefix: []const u8, name: []const u8, value: u32 };

const Constants = struct {
    items: [CONSTANTS_MAX]Constant = undefined,
    len: u32 = 0,

    fn slice(table: *const Constants) []const Constant {
        return table.items[0..table.len];
    }

    fn add(table: *Constants, constant: Constant) error{TooManyConstants}!void {
        if (table.len == CONSTANTS_MAX) return error.TooManyConstants;
        table.items[table.len] = constant;
        table.len += 1;
    }

    /// Names compare without case: the shaders spell `OP_GLYPH`, Zig spells `glyph`.
    fn find(table: *const Constants, prefix: []const u8, name: []const u8) ?Constant {
        for (table.slice()) |item| {
            if (!std.mem.eql(u8, item.prefix, prefix)) continue;
            if (std.ascii.eqlIgnoreCase(item.name, name)) return item;
        }
        return null;
    }
};

const ShaderField = struct { name: []const u8, offset: ?u32 };

const Fields = struct {
    items: [FIELDS_MAX]ShaderField = undefined,
    len: u32 = 0,

    fn slice(table: *const Fields) []const ShaderField {
        return table.items[0..table.len];
    }

    fn add(table: *Fields, field: ShaderField) error{TooManyFields}!void {
        if (table.len == FIELDS_MAX) return error.TooManyFields;
        table.items[table.len] = field;
        table.len += 1;
    }
};

fn strip_comment(line: []const u8) []const u8 {
    const end = std.mem.find(u8, line, "//") orelse line.len;
    return std.mem.trim(u8, line[0..end], " \t\r");
}

fn enum_prefix(name: []const u8) ?[]const u8 {
    for (ENUM_PREFIXES) |entry| {
        if (std.mem.startsWith(u8, name, entry.prefix)) return entry.prefix;
    }
    return null;
}

/// Reads the `uint OP_* = N;`, `uint SH_* = N;` and `uint FILL_* = N;` declarations of a
/// shader (`constant uint` in MSL, `const uint` in GLSL, `static const uint` in HLSL).
fn shader_constants(text: []const u8, out: *Constants) ParseError!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = strip_comment(raw);
        const at = std.mem.find(u8, line, "uint ") orelse continue;
        const rest = std.mem.trim(u8, line[at + "uint ".len ..], " \t");
        const name_end = std.mem.findAny(u8, rest, " =") orelse continue;
        const name = rest[0..name_end];
        const prefix = enum_prefix(name) orelse continue;
        const equals = std.mem.findScalar(u8, rest, '=') orelse return error.BadConstant;
        const value_text = std.mem.trim(u8, rest[equals + 1 ..], " \t;");
        const value = std.fmt.parseInt(u32, value_text, 10) catch return error.BadConstant;
        try out.add(.{ .prefix = prefix, .name = name[prefix.len..], .value = value });
    }
}

/// Reads the members of the `Op`, `ShapeKind` and `FillKind` enums; each has an explicit value.
fn zig_constants(text: []const u8, out: *Constants) ParseError!void {
    for (ENUM_PREFIXES) |entry| {
        const start = std.mem.find(u8, text, entry.decl) orelse return error.MissingEnum;
        const body_start = start + entry.decl.len;
        const body_end = std.mem.findPos(u8, text, body_start, "\n};") orelse
            return error.MissingEnum;
        var lines = std.mem.splitScalar(u8, text[body_start..body_end], '\n');
        while (lines.next()) |raw| {
            const line = strip_comment(raw);
            if (line.len == 0) continue;
            const equals = std.mem.findScalar(u8, line, '=') orelse return error.BadConstant;
            const name = std.mem.trim(u8, line[0..equals], " \t");
            const value_text = std.mem.trim(u8, line[equals + 1 ..], " \t,");
            const value = std.fmt.parseInt(u32, value_text, 10) catch return error.BadConstant;
            try out.add(.{ .prefix = entry.prefix, .name = name, .value = value });
        }
    }
}

/// Reads the field names of `struct Cmd { ... };` in declaration order, with the offset of an
/// `// offset N` comment when the line has one.
fn shader_fields(text: []const u8, out: *Fields) ParseError!void {
    const head = "struct Cmd {";
    const start = std.mem.find(u8, text, head) orelse return error.MissingStruct;
    const end = std.mem.findPos(u8, text, start, "\n};") orelse return error.MissingStruct;
    var lines = std.mem.splitScalar(u8, text[start + head.len .. end], '\n');
    while (lines.next()) |raw| {
        const code = strip_comment(raw);
        if (code.len == 0) continue;
        const offset = comment_offset(raw);
        const declaration = std.mem.trim(u8, code, " \t;");
        const space = std.mem.findAny(u8, declaration, " \t") orelse return error.BadField;
        var names = std.mem.splitScalar(u8, declaration[space + 1 ..], ',');
        var first = true;
        while (names.next()) |name_raw| {
            const name = std.mem.trim(u8, name_raw, " \t");
            if (name.len == 0) return error.BadField;
            try out.add(.{ .name = name, .offset = if (first) offset else null });
            first = false;
        }
    }
}

fn comment_offset(line: []const u8) ?u32 {
    const comment = std.mem.find(u8, line, "//") orelse return null;
    const tag = "offset ";
    const at = std.mem.findPos(u8, line, comment, tag) orelse return null;
    const digits = line[at + tag.len ..];
    const end = std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
    return std.fmt.parseInt(u32, digits[0..end], 10) catch null;
}

/// Reads the field names of `pub const Cmd = extern struct {` up to its first method.
fn zig_fields(text: []const u8, out: *Fields) ParseError!void {
    const head = "pub const Cmd = extern struct {";
    const start = std.mem.find(u8, text, head) orelse return error.MissingStruct;
    var lines = std.mem.splitScalar(u8, text[start + head.len ..], '\n');
    while (lines.next()) |raw| {
        if (std.mem.startsWith(u8, raw, "};")) break;
        if (std.mem.startsWith(u8, raw, "    pub fn ")) break;
        if (!std.mem.startsWith(u8, raw, "    ") or raw.len < 5 or raw[4] == ' ') continue;
        const line = strip_comment(raw);
        if (line.len == 0) continue;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        try out.add(.{ .name = line[0..colon], .offset = null });
    }
}

fn compare_constants(
    report: *Writer,
    label: []const u8,
    shader: *const Constants,
    zig: *const Constants,
) Writer.Error!u32 {
    var problems: u32 = 0;
    for (shader.slice()) |constant| {
        const match = zig.find(constant.prefix, constant.name) orelse {
            try report.print("{s}: {s}{s} has no member in the Zig enum\n", .{
                label, constant.prefix, constant.name,
            });
            problems += 1;
            continue;
        };
        if (match.value != constant.value) {
            try report.print("{s}: {s}{s} = {d}, Zig has {d}\n", .{
                label, constant.prefix, constant.name, constant.value, match.value,
            });
            problems += 1;
        }
    }
    members: for (zig.slice()) |member| {
        for (ZIG_ONLY) |only| {
            const same_prefix = std.mem.eql(u8, only.prefix, member.prefix);
            if (same_prefix and std.mem.eql(u8, only.name, member.name)) continue :members;
        }
        if (shader.find(member.prefix, member.name) == null) {
            try report.print("{s}: no constant for Zig member {s}{s}\n", .{
                label, member.prefix, member.name,
            });
            problems += 1;
        }
    }
    return problems;
}

fn compare_fields(
    report: *Writer,
    label: []const u8,
    language: Language,
    fields: *const Fields,
) Writer.Error!u32 {
    var problems: u32 = 0;
    const actual = fields.slice();
    switch (language) {
        .msl => {
            if (actual.len != MSL_FIELDS.len) problems += 1;
            for (MSL_FIELDS, 0..) |name, index| {
                if (index >= actual.len) break;
                if (!std.mem.eql(u8, name, actual[index].name)) problems += 1;
            }
        },
        .glsl, .hlsl => {
            if (actual.len != PACKED_FIELDS.len) problems += 1;
            for (PACKED_FIELDS, 0..) |field, index| {
                if (index >= actual.len) break;
                if (!std.mem.eql(u8, field.name, actual[index].name)) problems += 1;
                if (actual[index].offset != field.offset) problems += 1;
            }
        },
    }
    if (problems > 0) {
        try report.print("{s}: struct Cmd does not match the 80-byte Zig Cmd:", .{label});
        for (actual) |field| try report.print(" {s}", .{field.name});
        try report.writeAll("\n");
    }
    return problems;
}

fn compare_zig_layout(report: *Writer, text: []const u8, fields: *const Fields) !u32 {
    var problems: u32 = 0;
    const actual = fields.slice();
    var same = actual.len == ZIG_FIELDS.len;
    for (ZIG_FIELDS, 0..) |field, index| {
        if (index >= actual.len) break;
        if (!std.mem.eql(u8, field.name, actual[index].name)) same = false;
        var buffer: [64]u8 = undefined;
        const needle = try std.mem.print(&buffer, "@offsetOf(Cmd, \"{s}\") == {d})", .{
            field.name, field.offset,
        });
        if (std.mem.find(u8, text, needle) == null) {
            try report.print("{s}: no layout assert {s}\n", .{ ZIG_PATH, needle });
            problems += 1;
        }
    }
    if (!same) {
        try report.print("{s}: Cmd field order changed; update the shaders\n", .{ZIG_PATH});
        problems += 1;
    }
    var buffer: [32]u8 = undefined;
    const size = try std.mem.print(&buffer, "@sizeOf(Cmd) == {d})", .{CMD_BYTES});
    if (std.mem.find(u8, text, size) == null) {
        try report.print("{s}: no layout assert {s}\n", .{ ZIG_PATH, size });
        problems += 1;
    }
    return problems;
}

/// Checks the three shader sources against `gpu_shapes.zig`; returns the problem count.
fn check_sources(
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    report: *Writer,
) !u32 {
    const zig_text = (try read_file(arena, io, root, ZIG_PATH, report)) orelse return 1;
    var zig: Constants = .{};
    try zig_constants(zig_text, &zig);
    var zig_layout: Fields = .{};
    try zig_fields(zig_text, &zig_layout);
    var problems = try compare_zig_layout(report, zig_text, &zig_layout);
    for (SOURCES) |source| {
        const text = (try read_file(arena, io, root, source.path, report)) orelse {
            problems += 1;
            continue;
        };
        var constants: Constants = .{};
        try shader_constants(text, &constants);
        var fields: Fields = .{};
        try shader_fields(text, &fields);
        const before = problems;
        problems += try compare_constants(report, source.path, &constants, &zig);
        problems += try compare_fields(report, source.path, source.language, &fields);
        if (problems == before) {
            try report.print("{s}: ok ({d} constants, {d} Cmd fields)\n", .{
                source.path, constants.len, fields.len,
            });
        }
    }
    return problems;
}

fn read_file(
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    path: []const u8,
    report: *Writer,
) !?[]const u8 {
    const full = try std.fs.path.join(arena, &.{ root, path });
    return Io.Dir.cwd().readFileAlloc(io, full, arena, .limited(SOURCE_BYTES_MAX)) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try report.print("{s}: cannot read: {s}\n", .{ full, @errorName(err) });
                return null;
            },
        };
}

/// Checks the compiled shader files that exist; a missing file is not a problem.
fn check_bytecode(arena: std.mem.Allocator, io: Io, root: []const u8, report: *Writer) !u32 {
    var problems: u32 = 0;
    for ([_]Format{ .spirv, .dxil }) |format| {
        const full = try std.fs.path.join(arena, &.{ root, output_path(format) });
        const limit: std.Io.Limit = .limited(OUTPUT_BYTES_MAX);
        const code = Io.Dir.cwd().readFileAlloc(io, full, arena, limit) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.FileNotFound => {
                    try report.print("{s}: absent (not compiled on this host)\n", .{full});
                    continue;
                },
                else => {
                    try report.print("{s}: cannot read: {s}\n", .{ full, @errorName(err) });
                    problems += 1;
                    continue;
                },
            };
        if (validate(format, code)) |_| {
            try report.print("{s}: valid ({d} bytes)\n", .{ full, code.len });
        } else |err| {
            try report.print("{s}: invalid: {s}\n", .{ full, @errorName(err) });
            problems += 1;
        }
    }
    return problems;
}

fn output_path(format: Format) []const u8 {
    return switch (format) {
        .spirv => SPIRV_PATH,
        .dxil => DXIL_PATH,
    };
}

fn validate(format: Format, code: []const u8) (SpirvError || DxilError)!void {
    return switch (format) {
        .spirv => validate_spirv(code),
        .dxil => validate_dxil(code),
    };
}

const Outcome = enum { compiled, skipped, failed };

/// Runs the first compiler of `format` that is in PATH and checks its output.
fn compile(
    arena: std.mem.Allocator,
    io: Io,
    root: []const u8,
    format: Format,
    report: *Writer,
) !Outcome {
    const source = try std.fs.path.join(arena, &.{ root, switch (format) {
        .spirv => SOURCES[1].path,
        .dxil => SOURCES[2].path,
    } });
    const output = try std.fs.path.join(arena, &.{ root, output_path(format) });
    const candidates: []const []const []const u8 = switch (format) {
        .spirv => &.{
            &.{
                "glslc",
                "-fshader-stage=frag",
                "--target-env=vulkan1.0",
                "-O",
                "-o",
                output,
                source,
            },
            &.{ "glslangValidator", "-V", "-S", "frag", "-o", output, source },
        },
        .dxil => &.{
            &.{ "dxc", "-T", "ps_6_0", "-E", "main", "-Fo", output, source },
        },
    };
    const timeout: Io.Timeout = .{ .duration = .{
        .raw = .fromSeconds(COMPILE_TIMEOUT_SECONDS),
        .clock = .awake,
    } };
    for (candidates) |argv| {
        const result = std.process.run(arena, io, .{
            .argv = argv,
            .cwd = .inherit,
            .stdout_limit = .limited(OUTPUT_BYTES_MAX),
            .stderr_limit = .limited(OUTPUT_BYTES_MAX),
            .timeout = timeout,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => continue,
            else => {
                try report.print("{s}: {s} did not run: {s}\n", .{
                    @tagName(format), argv[0], @errorName(err),
                });
                return .failed;
            },
        };
        const success = switch (result.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!success) {
            try report.print("{s}: {s} failed:\n{s}{s}\n", .{
                @tagName(format), argv[0], result.stdout, result.stderr,
            });
            return .failed;
        }
        const code = try Io.Dir.cwd().readFileAlloc(io, output, arena, .limited(OUTPUT_BYTES_MAX));
        validate(format, code) catch |err| {
            try report.print("{s}: {s} wrote an invalid {s}: {s}\n", .{
                @tagName(format), argv[0], output, @errorName(err),
            });
            return .failed;
        };
        try report.print("{s}: {s} wrote {s} ({d} bytes)\n", .{
            @tagName(format), argv[0], output, code.len,
        });
        return .compiled;
    }
    try report.print("{s}: skipped: none of", .{@tagName(format)});
    for (candidates) |argv| try report.print(" {s}", .{argv[0]});
    try report.writeAll(" is in PATH on this host\n");
    return .skipped;
}

const Flag = enum { @"--check", @"--compile", @"--root", @"--help" };
const Options = struct { mode: Mode = .check, root: []const u8 = ".", help: bool = false };

fn parse_args(args: []const []const u8) error{ UnknownArgument, MissingValue }!Options {
    var options: Options = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const flag = std.meta.stringToEnum(Flag, args[index]) orelse return error.UnknownArgument;
        switch (flag) {
            .@"--check" => options.mode = .check,
            .@"--compile" => options.mode = .compile,
            .@"--help" => options.help = true,
            .@"--root" => {
                index += 1;
                if (index == args.len) return error.MissingValue;
                options.root = args[index];
            },
        }
    }
    return options;
}

const USAGE = "usage: compile_shaders [--check | --compile] [--root DIR]\n";

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var buffer: [4096]u8 = undefined;
    var stdout_file = std.Io.File.stdout().writer(io, &buffer);
    const out = &stdout_file.interface;
    defer out.flush() catch |err| std.debug.print("stdout: {s}\n", .{@errorName(err)});
    const options = parse_args(args[1..]) catch |err| switch (err) {
        error.UnknownArgument, error.MissingValue => {
            try out.print("compile_shaders: {s}\n" ++ USAGE, .{@errorName(err)});
            return 2;
        },
    };
    if (options.help) {
        try out.writeAll(USAGE);
        return 0;
    }
    var problems = try check_sources(arena, io, options.root, out);
    switch (options.mode) {
        .check => problems += try check_bytecode(arena, io, options.root, out),
        .compile => if (problems == 0) {
            for ([_]Format{ .spirv, .dxil }) |format| {
                switch (try compile(arena, io, options.root, format, out)) {
                    .compiled, .skipped => {},
                    .failed => problems += 1,
                }
            }
        },
    }
    if (problems == 0) {
        try out.writeAll("compile_shaders: ok\n");
        return 0;
    }
    try out.print("compile_shaders: {d} problem(s)\n", .{problems});
    return 1;
}

// The container checks below are the ones of `ui/gui/gpu_shaders.zig`; this tool builds
// without the GUI module, so it keeps its own form. Keep the two in step.

const SPIRV_MAGIC: u32 = 0x07230203;
const SPIRV_HEADER_WORDS = 5;
const SpirvError = error{ TooShort, Unaligned, BadMagic, BadVersion, BadBound, BadSchema };

fn validate_spirv(code: []const u8) SpirvError!void {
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

const DXBC_HEADER_BYTES = 32;
const DXBC_PARTS_MAX = 64;
const DxilError = error{
    TooShort,
    BadMagic,
    BadVersion,
    SizeMismatch,
    BadPartCount,
    BadPart,
    MissingDxil,
};

fn validate_dxil(code: []const u8) DxilError!void {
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

test "compile shaders: constants parse from each shader dialect and skip locals" {
    const text =
        \\constant uint OP_SHAPE = 0;
        \\const uint SH_RING = 2; // ring
        \\static const uint FILL_RADIAL = 3;
        \\const uint COMB_SMOOTH = 1;
        \\uint op = op_of(c);
        \\uint op_of(Cmd c) { return 0u; }
    ;
    var constants: Constants = .{};
    try shader_constants(text, &constants);
    try testing.expectEqual(3, constants.len);
    try testing.expectEqual(2, constants.find("SH_", "ring").?.value);
    try testing.expectEqual(3, constants.find("FILL_", "radial").?.value);
    var bad: Constants = .{};
    try testing.expectError(error.BadConstant, shader_constants("const uint OP_X = y;", &bad));
}

test "compile shaders: struct fields keep order, multi-name lines and offsets" {
    const text =
        \\struct Cmd {
        \\    float4 geo;          // offset 0
        \\    uint c0, c1;         // colors
        \\    ushort first, count; // offset 76: range
        \\};
    ;
    var fields: Fields = .{};
    try shader_fields(text, &fields);
    try testing.expectEqual(5, fields.len);
    try testing.expectEqualStrings("c1", fields.items[2].name);
    try testing.expectEqual(0, fields.items[0].offset.?);
    try testing.expectEqual(null, fields.items[1].offset);
    try testing.expectEqual(76, fields.items[3].offset.?);
    try testing.expectEqual(null, fields.items[4].offset);
    var missing: Fields = .{};
    try testing.expectError(error.MissingStruct, shader_fields("struct In {\n};", &missing));
}

test "compile shaders: a changed or missing constant is a problem" {
    const zig_text =
        \\pub const Op = enum(u8) {
        \\    shape = 0,
        \\    glyph = 3,
        \\    child = 4,
        \\};
        \\pub const ShapeKind = enum(u8) {
        \\    rect = 0,
        \\};
        \\pub const FillKind = enum(u8) {
        \\    none = 0,
        \\};
    ;
    var zig: Constants = .{};
    try zig_constants(zig_text, &zig);
    try testing.expectEqual(5, zig.len);
    var report: Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    var good: Constants = .{};
    try shader_constants(
        "const uint OP_SHAPE = 0;\nconst uint OP_GLYPH = 3;\n" ++
            "const uint SH_RECT = 0;\nconst uint FILL_NONE = 0;",
        &good,
    );
    try testing.expectEqual(0, try compare_constants(&report.writer, "good", &good, &zig));
    var bad: Constants = .{};
    try shader_constants(
        "const uint OP_SHAPE = 0;\nconst uint OP_GLYPH = 2;\nconst uint SH_RECT = 0;",
        &bad,
    );
    try testing.expectEqual(2, try compare_constants(&report.writer, "bad", &bad, &zig));
    try testing.expect(std.mem.find(u8, report.written(), "bad: OP_glyph = 2") == null);
    try testing.expect(std.mem.find(u8, report.written(), "bad: OP_GLYPH = 2, Zig has 3") != null);
    try testing.expect(std.mem.find(u8, report.written(), "FILL_none") != null);
}

test "compile shaders: SPIR-V and DXIL container checks" {
    var spirv: [20]u8 = @splat(0);
    std.mem.writeInt(u32, spirv[0..4], SPIRV_MAGIC, .little);
    std.mem.writeInt(u32, spirv[4..8], 0x00010300, .little);
    std.mem.writeInt(u32, spirv[12..16], 9, .little);
    try validate_spirv(&spirv);
    try testing.expectError(error.Unaligned, validate(.spirv, &(spirv ++ [_]u8{0})));
    spirv[0] = 0;
    try testing.expectError(error.BadMagic, validate_spirv(&spirv));

    var dxil: [48]u8 = @splat(0);
    @memcpy(dxil[0..4], "DXBC");
    std.mem.writeInt(u16, dxil[20..22], 1, .little);
    std.mem.writeInt(u32, dxil[24..28], dxil.len, .little);
    std.mem.writeInt(u32, dxil[28..32], 1, .little);
    std.mem.writeInt(u32, dxil[32..36], 36, .little);
    @memcpy(dxil[36..40], "DXIL");
    std.mem.writeInt(u32, dxil[40..44], 4, .little);
    try validate_dxil(&dxil);
    @memcpy(dxil[36..40], "SFI0");
    try testing.expectError(error.MissingDxil, validate(.dxil, &dxil));
    std.mem.writeInt(u32, dxil[24..28], 40, .little);
    try testing.expectError(error.SizeMismatch, validate_dxil(&dxil));
}

test "compile shaders: arguments decode to a mode" {
    try testing.expectEqual(Mode.check, (try parse_args(&.{})).mode);
    try testing.expectEqual(Mode.compile, (try parse_args(&.{"--compile"})).mode);
    try testing.expectEqualStrings("x", (try parse_args(&.{ "--root", "x" })).root);
    try testing.expectError(error.MissingValue, parse_args(&.{"--root"}));
    try testing.expectError(error.UnknownArgument, parse_args(&.{"--spirv"}));
}

test "compile shaders: the shader sources in the tree agree with gpu_shapes.zig" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var report: Writer.Allocating = .init(testing.allocator);
    defer report.deinit();
    const problems = try check_sources(arena_state.allocator(), testing.io, ".", &report.writer);
    if (problems != 0) std.debug.print("{s}", .{report.written()});
    try testing.expectEqual(0, problems);
}
