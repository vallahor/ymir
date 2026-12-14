//! Local inference. The translated declarations are the upstream v2.0.1 C ABI.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("sdl");
const app = @import("ymir_app");
const dictation_state = @import("gui").dictation_state;
const Model = app.SettingsPages.Model;
const Language = app.SettingsPages.Language;

pub const RATE = dictation_state.RATE;
pub const IDLE_UNLOAD_MS = dictation_state.IDLE_UNLOAD_MS;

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

fn Symbol(comptime name: [:0]const u8) type {
    return *const @TypeOf(@field(c, "SherpaOnnx" ++ name));
}

fn symbol(lib: *c.SDL_SharedObject, comptime name: [:0]const u8) Error!Symbol(name) {
    return @ptrCast(c.SDL_LoadFunction(lib, "SherpaOnnx" ++ name) orelse return error.WrongVersion);
}

const Api = struct {
    destroy: Symbol("DestroyOfflineRecognizer"),
    open: Symbol("CreateOfflineStream"),
    close: Symbol("DestroyOfflineStream"),
    accept: Symbol("AcceptWaveformOffline"),
    recognize: Symbol("DecodeOfflineStream"),
    result: Symbol("GetOfflineStreamResult"),
    release: Symbol("DestroyOfflineRecognizerResult"),
};

const CacheKey = struct {
    home_hash: u64,
    home_len: usize,
    model: Model,
    language: Language,
};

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

/// Reusable warm recognizer instance with a 10-minute idle unload timer.
pub const Cache = struct {
    mutex: std.Io.Mutex = .init,
    tracker: dictation_state.WarmTracker(CacheKey) = .{},
    home_buf: [std.fs.max_path_bytes]u8 = undefined,
    home_len: usize = 0,
    dll: ?*c.SDL_SharedObject = null,
    lib: ?*c.SDL_SharedObject = null,
    fns: ?Api = null,
    recognizer: ?*const c.SherpaOnnxOfflineRecognizer = null,

    pub fn deinit(self: *Cache, io: std.Io) void {
        self.unload(io);
    }

    pub fn is_loaded(self: *const Cache) bool {
        return self.recognizer != null;
    }

    /// Unloads the cached recognizer if it has been idle for at least `IDLE_UNLOAD_MS`.
    /// Non-blocking: returns false immediately if a decode is currently in progress.
    pub fn tick_idle(self: *Cache, io: std.Io, now_ms: u64) bool {
        if (!self.mutex.tryLock()) return false;
        defer self.mutex.unlock(io);
        if (!self.tracker.should_unload(now_ms)) return false;
        self.unload_locked();
        return true;
    }

    pub fn unload(self: *Cache, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.unload_locked();
    }

    fn unload_locked(self: *Cache) void {
        if (self.recognizer) |rec| {
            if (self.fns) |fns| fns.destroy(rec);
        }
        self.recognizer = null;
        self.fns = null;
        if (self.lib) |lib| c.SDL_UnloadObject(lib);
        self.lib = null;
        if (self.dll) |runtime| c.SDL_UnloadObject(runtime);
        self.dll = null;
        self.home_len = 0;
        self.tracker.mark_unloaded();
    }

    fn matches_locked(self: *const Cache, key: CacheKey, home: []const u8) bool {
        if (self.recognizer == null or self.fns == null) return false;
        if (!self.tracker.matches(key)) return false;
        return std.mem.eql(u8, self.home_buf[0..self.home_len], home);
    }

    fn ensure_loaded_locked(
        self: *Cache,
        gpa: std.mem.Allocator,
        io: std.Io,
        home: []const u8,
        model: Model,
        language: Language,
        now_ms: u64,
    ) Error!void {
        if (!std.fs.path.isAbsolute(home)) return error.MissingEngine;
        if (home.len > self.home_buf.len) return error.MissingEngine;
        const key: CacheKey = .{
            .home_hash = std.hash.Wyhash.hash(0, home),
            .home_len = home.len,
            .model = model,
            .language = language,
        };
        if (self.matches_locked(key, home)) {
            self.tracker.touch(now_ms);
            return;
        }
        self.unload_locked();

        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        const arena = memory.allocator();
        const parts = [_][]const u8{ home, ".ymir", "lib", "sherpa-onnx-2.0.1" };
        const library_dir = try std.fs.path.join(arena, &parts);
        const dll: ?*c.SDL_SharedObject = if (builtin.os.tag == .windows) blk: {
            const runtime = try std.fs.path.joinZ(arena, &.{ library_dir, "onnxruntime.dll" });
            break :blk c.SDL_LoadObject(runtime) orelse return error.MissingEngine;
        } else null;
        errdefer if (dll) |runtime| c.SDL_UnloadObject(runtime);

        const path = try std.fs.path.joinZ(arena, &.{ library_dir, API_FILE });
        const lib = c.SDL_LoadObject(path) orelse return error.MissingEngine;
        errdefer c.SDL_UnloadObject(lib);

        const version = try symbol(lib, "GetVersionStr");
        if (!std.mem.eql(u8, std.mem.span(version()), "2.0.1")) return error.WrongVersion;
        const create = try symbol(lib, "CreateOfflineRecognizer");
        const fns: Api = .{
            .destroy = try symbol(lib, "DestroyOfflineRecognizer"),
            .open = try symbol(lib, "CreateOfflineStream"),
            .close = try symbol(lib, "DestroyOfflineStream"),
            .accept = try symbol(lib, "AcceptWaveformOffline"),
            .recognize = try symbol(lib, "DecodeOfflineStream"),
            .result = try symbol(lib, "GetOfflineStreamResult"),
            .release = try symbol(lib, "DestroyOfflineRecognizerResult"),
        };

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

        @memcpy(self.home_buf[0..home.len], home);
        self.home_len = home.len;
        self.dll = dll;
        self.lib = lib;
        self.fns = fns;
        self.recognizer = recognizer;
        self.tracker.mark_loaded(key, now_ms);
    }

    /// Decodes `pcm` using the cached recognizer, loading it on first use or key change.
    pub fn decode(
        self: *Cache,
        gpa: std.mem.Allocator,
        io: std.Io,
        home: []const u8,
        model: Model,
        language: Language,
        pcm: []const f32,
        now_ms: u64,
    ) Error![]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.ensure_loaded_locked(gpa, io, home, model, language, now_ms);
        self.tracker.touch(now_ms);
        const fns = self.fns.?;
        const recognizer = self.recognizer.?;
        const stream = fns.open(recognizer) orelse return error.DecodeFailed;
        defer fns.close(stream);
        fns.accept(stream, RATE, pcm.ptr, @intCast(pcm.len));
        fns.recognize(recognizer, stream);
        const res = fns.result(stream) orelse return error.DecodeFailed;
        defer fns.release(res);
        if (res.*.text == null) return error.NoSpeech;
        const words = std.mem.trim(u8, std.mem.span(res.*.text), " \r\n\t");
        if (words.len == 0) return error.NoSpeech;
        if (words.len > app.composer.TEXT_BYTES_MAX) return error.TextTooLong;
        if (!std.unicode.utf8ValidateSlice(words)) return error.DecodeFailed;
        return gpa.dupe(u8, words);
    }
};

/// Never search the launch directory for executable code. The engine belongs to the user.
pub fn decode(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    model: Model,
    language: Language,
    pcm: []const f32,
) Error![]u8 {
    var cache: Cache = .{};
    defer cache.deinit(io);
    return cache.decode(gpa, io, home, model, language, pcm, 0);
}
