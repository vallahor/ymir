//! Local inference. The translated declarations are the upstream v2.0.1 C ABI.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("sdl");
const app = @import("ymir_app");
const Model = app.SettingsPages.Model;
const Language = app.SettingsPages.Language;

pub const RATE = 16000;
pub const Error = error{
    MissingEngine,
    WrongVersion,
    MissingModel,
    DecodeFailed,
    NoSpeech,
    TextTooLong,
    OutOfMemory,
};
const API_FILE = switch (builtin.os.tag) {
    .macos => "libsherpa-onnx-c-api.dylib",
    .windows => "sherpa-onnx-c-api.dll",
    else => "libsherpa-onnx-c-api.so",
};

fn symbol(
    lib: *c.SDL_SharedObject,
    comptime name: [:0]const u8,
) Error!*const @TypeOf(@field(c, "SherpaOnnx" ++ name)) {
    return @ptrCast(c.SDL_LoadFunction(lib, "SherpaOnnx" ++ name) orelse return error.WrongVersion);
}

fn model_file(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    name: []const u8,
) Error![:0]const u8 {
    const path = try std.fs.path.joinZ(arena, &.{ dir, name });
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return error.MissingModel;
    return path;
}

/// Never search the launch directory for executable code. The engine belongs to the user.
pub fn decode(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    model: Model,
    language: Language,
    pcm: []const f32,
) Error![]u8 {
    if (!std.fs.path.isAbsolute(home)) return error.MissingEngine;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const parts = [_][]const u8{ home, ".ymir", "lib", "sherpa-onnx-2.0.1" };
    const library_dir = try std.fs.path.join(arena, &parts);
    const dll: ?*c.SDL_SharedObject = if (builtin.os.tag == .windows) blk: {
        const runtime = try std.fs.path.joinZ(arena, &.{ library_dir, "onnxruntime.dll" });
        break :blk c.SDL_LoadObject(runtime) orelse return error.MissingEngine;
    } else null;
    defer if (dll) |runtime| c.SDL_UnloadObject(runtime);
    const path = try std.fs.path.joinZ(arena, &.{ library_dir, API_FILE });
    const lib = c.SDL_LoadObject(path) orelse return error.MissingEngine;
    defer c.SDL_UnloadObject(lib);
    const version = try symbol(lib, "GetVersionStr");
    if (!std.mem.eql(u8, std.mem.span(version()), "2.0.1")) return error.WrongVersion;
    const create = try symbol(lib, "CreateOfflineRecognizer");
    const destroy = try symbol(lib, "DestroyOfflineRecognizer");
    const open = try symbol(lib, "CreateOfflineStream");
    const close = try symbol(lib, "DestroyOfflineStream");
    const accept = try symbol(lib, "AcceptWaveformOffline");
    const recognize = try symbol(lib, "DecodeOfflineStream");
    const result = try symbol(lib, "GetOfflineStreamResult");
    const release = try symbol(lib, "DestroyOfflineRecognizerResult");
    var config = std.mem.zeroes(c.SherpaOnnxOfflineRecognizerConfig);
    config.feat_config = .{ .sample_rate = RATE, .feature_dim = 80 };
    const m = &config.model_config;
    m.num_threads = 2;
    m.provider = "cpu";
    const dir = try std.fs.path.join(arena, &.{ home, ".ymir", "models", @tagName(model) });
    switch (model) {
        .@"parakeet-v3" => {
            m.tokens = try model_file(arena, io, dir, "tokens.txt");
            m.transducer.encoder = try model_file(arena, io, dir, "encoder.int8.onnx");
            m.transducer.decoder = try model_file(arena, io, dir, "decoder.int8.onnx");
            m.transducer.joiner = try model_file(arena, io, dir, "joiner.int8.onnx");
        },
        .@"whisper-turbo" => {
            m.tokens = try model_file(arena, io, dir, "turbo-tokens.txt");
            m.whisper.encoder = try model_file(arena, io, dir, "turbo-encoder.int8.onnx");
            m.whisper.decoder = try model_file(arena, io, dir, "turbo-decoder.int8.onnx");
            m.whisper.task = "transcribe";
            m.whisper.language = if (language == .auto) "" else @tagName(language).ptr;
        },
    }
    const recognizer = create(&config) orelse return error.DecodeFailed;
    defer destroy(recognizer);
    const stream = open(recognizer) orelse return error.DecodeFailed;
    defer close(stream);
    accept(stream, RATE, pcm.ptr, @intCast(pcm.len));
    recognize(recognizer, stream);
    const res = result(stream) orelse return error.DecodeFailed;
    defer release(res);
    if (res.*.text == null) return error.NoSpeech;
    const words = std.mem.trim(u8, std.mem.span(res.*.text), " \r\n\t");
    if (words.len == 0) return error.NoSpeech;
    if (words.len > app.composer.TEXT_BYTES_MAX) return error.TextTooLong;
    if (!std.unicode.utf8ValidateSlice(words)) return error.DecodeFailed;
    return gpa.dupe(u8, words);
}
