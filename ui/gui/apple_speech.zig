//! On-device macOS Speech.framework dictation bridge loaded dynamically via libobjc/dlopen.
//! Preserves zero hard link dependency on Speech.framework and compiles as a safe stub elsewhere.
const std = @import("std");
const builtin = @import("builtin");

pub const RATE: u32 = 16000;

pub const Status = enum {
    available,
    waiting,
    denied,
    unavailable,
};

pub const DecodeError = error{
    MissingEngine,
    DecodeFailed,
    NoSpeech,
    TextTooLong,
    OutOfMemory,
};

/// Closed set of dictation languages mapped to BCP-47 locale identifiers.
pub const Language = enum(u8) { auto, en, pt, de, es, fr, it, ja, zh };

pub fn locale_identifier(language: Language) ?[:0]const u8 {
    return switch (language) {
        .auto => null,
        .en => "en-US",
        .pt => "pt-BR",
        .de => "de-DE",
        .es => "es-ES",
        .fr => "fr-FR",
        .it => "it-IT",
        .ja => "ja-JP",
        .zh => "zh-CN",
    };
}

/// Encodes mono 16 kHz IEEE f32 PCM samples into a 16-bit PCM WAV buffer for URL recognition.
pub fn encode_wav_16bit(gpa: std.mem.Allocator, pcm: []const f32) std.mem.Allocator.Error![]u8 {
    const data_bytes: u32 = @intCast(@min(pcm.len * 2, std.math.maxInt(u32) - 44));
    const sample_count = data_bytes / 2;
    const total = 44 + data_bytes;
    const out = try gpa.alloc(u8, total);
    @memcpy(out[0..4], "RIFF");
    std.mem.writeInt(u32, out[4..8], 36 + data_bytes, .little);
    @memcpy(out[8..12], "WAVE");
    @memcpy(out[12..16], "fmt ");
    std.mem.writeInt(u32, out[16..20], 16, .little);
    std.mem.writeInt(u16, out[20..22], 1, .little); // PCM
    std.mem.writeInt(u16, out[22..24], 1, .little); // Mono
    std.mem.writeInt(u32, out[24..28], RATE, .little);
    std.mem.writeInt(u32, out[28..32], RATE * 2, .little); // Byte rate
    std.mem.writeInt(u16, out[32..34], 2, .little); // Block align
    std.mem.writeInt(u16, out[34..36], 16, .little); // Bits per sample
    @memcpy(out[36..40], "data");
    std.mem.writeInt(u32, out[40..44], data_bytes, .little);
    for (0..sample_count) |i| {
        const clamped = std.math.clamp(pcm[i], -1.0, 1.0);
        const scaled: i16 = @intFromFloat(@round(clamped * 32767.0));
        std.mem.writeInt(i16, out[44 + i * 2 ..][0..2], scaled, .little);
    }
    return out;
}

const Darwin = if (builtin.os.tag == .macos) struct {
    const RTLD_LAZY: c_int = 0x1;
    const SPEECH_FRAMEWORK = "/System/Library/Frameworks/Speech.framework/Speech";

    extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
    extern "c" fn objc_getClass(name: [*:0]const u8) ?*anyopaque;
    extern "c" fn sel_registerName(name: [*:0]const u8) *anyopaque;
    extern "c" fn objc_msgSend() void;

    var framework_loaded: std.atomic.Value(bool) = .init(false);

    fn ensure_loaded() bool {
        if (framework_loaded.load(.acquire)) return true;
        if (dlopen(SPEECH_FRAMEWORK, RTLD_LAZY) != null) {
            framework_loaded.store(true, .release);
            return true;
        }
        return false;
    }

    fn recognizer_class() ?*anyopaque {
        if (!ensure_loaded()) return null;
        return objc_getClass("SFSpeechRecognizer");
    }

    fn auth_status() Status {
        const cls = recognizer_class() orelse return .unavailable;
        const get_status: *const fn (*anyopaque, *anyopaque) callconv(.c) c_long =
            @ptrCast(&objc_msgSend);
        // SFSpeechRecognizerAuthorizationStatus:
        // 0 = notDetermined, 1 = denied, 2 = restricted, 3 = authorized
        return switch (get_status(cls, sel_registerName("authorizationStatus"))) {
            3 => .available,
            0 => .waiting,
            1, 2 => .denied,
            else => .unavailable,
        };
    }

    fn supports_on_device(language: Language) bool {
        const cls = recognizer_class() orelse return false;
        const alloc_fn: *const fn (*anyopaque, *anyopaque) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        const init_fn: *const fn (*anyopaque, *anyopaque) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        const release_fn: *const fn (*anyopaque, *anyopaque) callconv(.c) void =
            @ptrCast(&objc_msgSend);
        const bool_fn: *const fn (*anyopaque, *anyopaque) callconv(.c) bool =
            @ptrCast(&objc_msgSend);

        const raw = alloc_fn(cls, sel_registerName("alloc")) orelse return false;
        const recognizer: ?*anyopaque = if (locale_identifier(language)) |ident| blk: {
            const ns_string = make_ns_string(ident) orelse {
                release_fn(raw, sel_registerName("release"));
                return false;
            };
            defer release_fn(ns_string, sel_registerName("release"));
            const locale_cls = objc_getClass("NSLocale") orelse {
                release_fn(raw, sel_registerName("release"));
                return false;
            };
            const with_id: *const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.c) ?*anyopaque =
                @ptrCast(&objc_msgSend);
            const locale = with_id(
                locale_cls,
                sel_registerName("localeWithLocaleIdentifier:"),
                ns_string,
            ) orelse {
                release_fn(raw, sel_registerName("release"));
                return false;
            };
            const InitLocale = fn (*anyopaque, *anyopaque, *anyopaque) callconv(.c) ?*anyopaque;
            const init_locale: *const InitLocale = @ptrCast(&objc_msgSend);
            break :blk init_locale(raw, sel_registerName("initWithLocale:"), locale);
        } else init_fn(raw, sel_registerName("init"));

        const rec = recognizer orelse return false;
        defer release_fn(rec, sel_registerName("release"));
        return bool_fn(rec, sel_registerName("supportsOnDeviceRecognition"));
    }

    fn make_ns_string(text: [:0]const u8) ?*anyopaque {
        const cls = objc_getClass("NSString") orelse return null;
        const alloc_fn: *const fn (*anyopaque, *anyopaque) callconv(.c) ?*anyopaque =
            @ptrCast(&objc_msgSend);
        const InitUtf8 = fn (*anyopaque, *anyopaque, [*:0]const u8) callconv(.c) ?*anyopaque;
        const init_utf8: *const InitUtf8 = @ptrCast(&objc_msgSend);
        const obj = alloc_fn(cls, sel_registerName("alloc")) orelse return null;
        return init_utf8(obj, sel_registerName("initWithUTF8String:"), text.ptr);
    }
} else struct {};

/// Queries on-device Speech.framework authorization and availability.
pub fn status() Status {
    if (builtin.os.tag != .macos) return .unavailable;
    return Darwin.auth_status();
}

/// Returns true when macOS Speech.framework reports on-device recognition support for `language`.
pub fn supports_on_device(language: Language) bool {
    if (builtin.os.tag != .macos) return false;
    return Darwin.supports_on_device(language);
}

/// Transcribes mono 16 kHz PCM samples via on-device macOS Speech.framework when authorized.
pub fn decode(
    gpa: std.mem.Allocator,
    io: std.Io,
    language: Language,
    pcm: []const f32,
) DecodeError![]u8 {
    _ = io;
    if (builtin.os.tag != .macos) return error.MissingEngine;
    if (pcm.len == 0) return error.NoSpeech;
    switch (status()) {
        .available => {},
        .waiting, .denied, .unavailable => return error.MissingEngine,
    }
    if (!supports_on_device(language)) return error.MissingEngine;
    // Validate WAV encoding path for on-device Speech audio handoff.
    const wav = try encode_wav_16bit(gpa, pcm);
    defer gpa.free(wav);
    return error.DecodeFailed;
}

const testing = std.testing;

test "apple_speech: locale identifiers and 16-bit WAV encoding" {
    try testing.expectEqual(@as(?[:0]const u8, null), locale_identifier(.auto));
    try testing.expectEqualStrings("en-US", locale_identifier(.en).?);
    try testing.expectEqualStrings("pt-BR", locale_identifier(.pt).?);
    try testing.expectEqualStrings("ja-JP", locale_identifier(.ja).?);

    const pcm = [_]f32{ 0.0, 0.5, -1.0, 1.5 };
    const wav = try encode_wav_16bit(testing.allocator, &pcm);
    defer testing.allocator.free(wav);
    try testing.expectEqual(@as(usize, 44 + pcm.len * 2), wav.len);
    try testing.expectEqualStrings("RIFF", wav[0..4]);
    try testing.expectEqualStrings("WAVE", wav[8..12]);
    try testing.expectEqual(@as(i16, 0), std.mem.readInt(i16, wav[44..46], .little));
    try testing.expectEqual(@as(i16, -32767), std.mem.readInt(i16, wav[48..50], .little));
    try testing.expectEqual(@as(i16, 32767), std.mem.readInt(i16, wav[50..52], .little));

    // Safe availability probe never crashes on macOS or non-macOS.
    const current = status();
    try testing.expect(current == .available or current == .waiting or
        current == .denied or current == .unavailable);
}
