//! The window owns capture. Only immutable samples go to the local decoder.
const Microphone = @This();
const std = @import("std");
const c = @import("sdl");
const screens = @import("ymir_app");
const App = screens.App;
const settings = screens.SettingsPages;
const sherpa = @import("sherpa.zig");
const dictation_state = @import("gui").dictation_state;
const apple_speech = @import("gui").apple_speech;
const permission = @import("mic_permission.zig");
const Allocator = std.mem.Allocator;

pub const SpeechEngine = settings.SpeechEngine;
pub const SAMPLES_MAX = dictation_state.SAMPLES_MAX;
pub const WARNING_SAMPLES = dictation_state.WARNING_SAMPLES;
pub const IDLE_UNLOAD_MS = dictation_state.IDLE_UNLOAD_MS;

const READ_CHUNK_SAMPLES = sherpa.RATE;
const STALL_MS = 5000;
const PERMISSION_MS = 120_000;
const METER_INTERVAL_MS = 60;
const Result = sherpa.Error![]u8;
const InterimResult = struct {
    generation: u64,
    snapshot: []f32,
    outcome: Result,
};
const Stream = enum(usize) {
    _,
    fn ptr(stream: Stream) *c.SDL_AudioStream {
        return @ptrFromInt(@backingInt(stream));
    }
};

audio: bool = false,
listed: bool = false,
stream: ?Stream = null,
samples: dictation_state.SampleBuffer = .{},
started_ms: u64 = 0,
last_meter_ms: u64 = 0,
peak_window: f32 = 0,
last_input: u64 = 0,
target: u64 = 0,
engine: SpeechEngine = .sherpa,
model: settings.Model = .@"parakeet-v3",
language: settings.Language = .auto,
device: settings.Device = .default,
sherpa_cache: sherpa.Cache = .{},
interim: dictation_state.InterimState = .{},
future: ?std.Io.Future(Result) = null,
ready: std.Io.Event = .unset,
interim_future: ?std.Io.Future(InterimResult) = null,
interim_ready: std.Io.Event = .unset,

fn stop(mic: *Microphone) void {
    if (mic.stream) |stream| c.SDL_DestroyAudioStream(stream.ptr());
    mic.stream = null;
}

/// One-shot soft warning flag set once recording crosses 4:45 (15 seconds before the 5:00 cap).
pub fn take_duration_warning(mic: *Microphone) bool {
    return mic.samples.take_duration_warning();
}

/// Current interim transcript preview while recording; empty when stopped or canceled.
pub fn interim_text(mic: *const Microphone) []const u8 {
    return mic.interim.text();
}

/// Unloads the cached local recognizer if it has been idle for at least 10 minutes.
pub fn tick_idle(mic: *Microphone, io: std.Io, now_ms: u64) bool {
    return mic.sherpa_cache.tick_idle(io, now_ms);
}

pub fn deinit(mic: *Microphone, gpa: Allocator, io: std.Io) void {
    mic.stop();
    if (mic.interim_future) |*future| {
        const res = future.await(io);
        gpa.free(res.snapshot);
        if (res.outcome) |words| gpa.free(words) else |_| {}
    }
    if (mic.future) |*future| {
        if (future.await(io)) |words| gpa.free(words) else |_| {}
    }
    mic.interim.deinit(gpa);
    mic.samples.deinit(gpa);
    mic.sherpa_cache.deinit(io);
    if (mic.audio) c.SDL_QuitSubSystem(c.SDL_INIT_AUDIO);
    mic.* = undefined;
}

fn init_audio(mic: *Microphone) bool {
    if (!mic.audio) mic.audio = c.SDL_InitSubSystem(c.SDL_INIT_AUDIO);
    return mic.audio;
}

/// Keep a name identity across restarts. Never persist an ephemeral SDL device number.
fn devices(list: *settings.Devices, wanted: settings.Device) ?c.SDL_AudioDeviceID {
    list.count = 0;
    var count: c_int = 0;
    const ids = c.SDL_GetAudioRecordingDevices(&count) orelse return null;
    defer c.SDL_free(ids);
    var found: ?c.SDL_AudioDeviceID = if (wanted == .default)
        c.SDL_AUDIO_DEVICE_DEFAULT_RECORDING
    else
        null;
    const limit: usize = @intCast(std.math.clamp(count, 0, settings.Devices.MAX));
    for (ids[0..limit]) |id| {
        const name = std.mem.span(c.SDL_GetAudioDeviceName(id) orelse continue);
        if (name.len == 0 or name.len > settings.Devices.NAME_MAX) continue;
        const key: settings.Device = @fromBackingInt(std.hash.Fnv1a_32.hash(name));
        if (key == .default) continue;
        if (std.mem.findScalar(settings.Device, list.ids[0..list.count], key) != null) continue;
        if (key == wanted) found = id;
        const i = list.count;
        list.ids[i] = key;
        list.lengths[i] = @intCast(name.len);
        @memcpy(list.names[i][0..name.len], name);
        list.count += 1;
    }
    return found;
}

fn destination(app: *const App) u64 {
    const session = app.current() orelse "";
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, app.project_root()), session);
}

fn speech_language(language: settings.Language) apple_speech.Language {
    return switch (language) {
        .auto => .auto,
        .en => .en,
        .pt => .pt,
        .de => .de,
        .es => .es,
        .fr => .fr,
        .it => .it,
        .ja => .ja,
        .zh => .zh,
    };
}

fn decode_pcm(
    mic: *Microphone,
    gpa: Allocator,
    io: std.Io,
    home: []const u8,
    pcm: []const f32,
    now_ms: u64,
) Result {
    return switch (mic.engine) {
        .sherpa => mic.sherpa_cache.decode(gpa, io, home, mic.model, mic.language, pcm, now_ms),
        .apple_speech => apple_speech.decode(
            gpa,
            io,
            speech_language(mic.language),
            pcm,
        ),
    };
}

fn execute(mic: *Microphone, gpa: Allocator, io: std.Io, home: []const u8, now_ms: u64) Result {
    defer mic.ready.set(io);
    return mic.decode_pcm(gpa, io, home, mic.samples.slice(), now_ms);
}

fn execute_interim(
    mic: *Microphone,
    gpa: Allocator,
    io: std.Io,
    home: []const u8,
    snapshot: []f32,
    generation: u64,
    now_ms: u64,
) InterimResult {
    defer mic.interim_ready.set(io);
    return .{
        .generation = generation,
        .snapshot = snapshot,
        .outcome = mic.decode_pcm(gpa, io, home, snapshot, now_ms),
    };
}

fn poll_interim(mic: *Microphone, gpa: Allocator, io: std.Io, active: bool) bool {
    const job = &(mic.interim_future orelse return false);
    if (!mic.interim_ready.isSet()) return false;
    const res = job.await(io);
    mic.interim_future = null;
    mic.interim_ready = .unset;
    gpa.free(res.snapshot);
    const words = res.outcome catch return false;
    if (!active) {
        gpa.free(words);
        return false;
    }
    return mic.interim.apply(gpa, res.generation, words);
}

fn fail(mic: *Microphone, app: *App, now: u64, msg: []const u8) bool {
    mic.stop();
    mic.samples.reset();
    mic.interim.clear(app.gpa);
    app.composer.reset_voice_hud();
    app.composer.voice = if (app.client_settings.mic_enabled) .idle else .off;
    app.toasts.push_error(msg, now);
    return true;
}

pub fn pump(mic: *Microphone, app: *App, io: std.Io, home: ?[]const u8, now: u64) bool {
    const cs = &app.client_settings;
    const composer = &app.composer;
    const clicked = composer.mic_clicked;
    composer.mic_clicked = false;
    const canceled = composer.mic_cancel_clicked;
    composer.mic_cancel_clicked = false;

    const interim_changed = mic.poll_interim(app.gpa, io, composer.voice == .recording);

    const listing = app.settings_window.shown and app.settings_window.schema_page == .voice;
    if (listing and !mic.listed) {
        mic.listed = true;
        if (mic.init_audio()) _ = devices(&cs.inputs, cs.mic_device);
        return true;
    }
    mic.listed = listing;
    if (mic.future) |*job| {
        if (!mic.ready.isSet()) return interim_changed;
        const result = job.await(io);
        mic.future = null;
        mic.ready = .unset;
        composer.voice = if (cs.mic_enabled) .idle else .off;
        const words = result catch |err| return mic.fail(app, now, switch (err) {
            error.MissingEngine, error.WrongVersion => switch (mic.engine) {
                .sherpa => "Install sherpa-onnx 2.0.1 in ~/.ymir/lib.",
                .apple_speech => "On-device Apple Speech is unavailable or denied.",
            },
            error.MissingModel => "The selected model is missing from ~/.ymir/models.",
            error.NoSpeech => "No speech recognized.",
            else => "Could not transcribe the recording.",
        });
        defer app.gpa.free(words);
        if (!cs.mic_enabled or mic.target != destination(app))
            return mic.fail(app, now, "Dictation canceled: the destination changed.");
        const inserted = composer.insert_at_caret(app.gpa, words, now) catch false;
        if (!inserted) return mic.fail(app, now, "The transcript does not fit in the composer.");
        app.focus = .composer;
        return true;
    }
    if (composer.voice != .recording) _ = mic.tick_idle(io, now);
    if (!cs.mic_enabled) {
        mic.stop();
        mic.interim.clear(app.gpa);
        defer composer.voice = .off;
        return composer.voice != .off or interim_changed;
    }
    if (composer.voice == .off) {
        composer.voice = .idle;
        return true;
    }
    if (composer.voice != .idle and mic.target != destination(app))
        return mic.fail(app, now, "Dictation canceled: the destination changed.");
    if (composer.voice == .idle and !clicked) return interim_changed;
    if (composer.voice == .idle) {
        mic.target = destination(app);
        mic.engine = cs.mic_engine;
        mic.model = cs.mic_model;
        mic.language = cs.mic_language;
        mic.device = cs.mic_device;
        mic.last_input = now;
    }
    if (composer.voice != .recording) {
        switch (permission.status(composer.voice == .idle)) {
            .denied => return mic.fail(app, now, "Microphone denied. Check privacy settings."),
            .waiting => {
                if (now -| mic.last_input > PERMISSION_MS)
                    return mic.fail(app, now, "Microphone permission request timed out.");
                defer composer.voice = .permission;
                return composer.voice != .permission;
            },
            .allowed => {},
        }
        if (!mic.init_audio()) return mic.fail(app, now, "Could not initialize audio capture.");
        const id = devices(&cs.inputs, mic.device) orelse
            return mic.fail(app, now, "The selected microphone is unavailable.");
        mic.samples.reset();
        _ = mic.samples.reserve_for_read(app.gpa, READ_CHUNK_SAMPLES) catch
            return mic.fail(app, now, "Not enough memory to record.");
        const spec: c.SDL_AudioSpec = .{
            .freq = sherpa.RATE,
            .format = c.SDL_AUDIO_F32,
            .channels = 1,
        };
        const stream = c.SDL_OpenAudioDeviceStream(id, &spec, null, null) orelse
            return mic.fail(app, now, "Cannot open microphone. Check the device and permission.");
        mic.stream = @fromBackingInt(@intFromPtr(stream));
        if (!c.SDL_ResumeAudioStreamDevice(stream))
            return mic.fail(app, now, "Could not start the microphone.");
        mic.started_ms = now;
        mic.last_meter_ms = now;
        mic.peak_window = 0;
        mic.last_input = now;
        mic.interim.begin(app.gpa, now);
        composer.reset_voice_hud();
        composer.voice = .recording;
        return true;
    }
    if (canceled) {
        mic.stop();
        mic.samples.reset();
        mic.interim.clear(app.gpa);
        composer.reset_voice_hud();
        composer.voice = if (cs.mic_enabled) .idle else .off;
        return true;
    }
    const stream = mic.stream.?.ptr();
    const buffer = mic.samples.reserve_for_read(app.gpa, READ_CHUNK_SAMPLES) catch
        return mic.fail(app, now, "Not enough memory to continue recording.");
    if (buffer.len > 0) {
        const bytes = c.SDL_GetAudioStreamData(
            stream,
            buffer.ptr,
            @intCast(buffer.len * @sizeOf(f32)),
        );
        if (bytes < 0) return mic.fail(app, now, "The microphone stopped responding.");
        if (bytes > 0) mic.last_input = now;
        const added = @divExact(@as(usize, @intCast(bytes)), @sizeOf(f32));
        if (added > 0) {
            var sum_sq: f64 = 0;
            for (buffer[0..added]) |sample| {
                const v: f64 = @floatCast(sample);
                sum_sq += v * v;
            }
            const rms: f32 = @floatCast(@sqrt(sum_sq / @as(f64, @floatFromInt(added))));
            mic.peak_window = @max(mic.peak_window, rms);
        }
        mic.samples.commit(added);
    }
    if (now -| mic.last_input > STALL_MS) return mic.fail(app, now, "No audio from microphone.");
    var hud_changed = interim_changed;
    const elapsed_s: u32 = @intCast((now -| mic.started_ms) / 1000);
    if (elapsed_s != composer.voice_elapsed_s) {
        composer.voice_elapsed_s = elapsed_s;
        hud_changed = true;
    }
    if (now -| mic.last_meter_ms >= METER_INTERVAL_MS) {
        mic.last_meter_ms = now;
        const scaled = @sqrt(@max(0.0, mic.peak_window)) * 280.0;
        const lvl: u8 = @intFromFloat(std.math.clamp(@round(scaled), 0.0, 100.0));
        composer.push_voice_level(lvl);
        mic.peak_window = 0;
        hud_changed = true;
    }
    if (!clicked and !mic.samples.is_full()) {
        if (home) |root| {
            if (mic.interim.should_request(now, mic.samples.len, mic.interim_future != null)) {
                if (app.gpa.dupe(f32, mic.samples.slice())) |snapshot| {
                    const gen = mic.interim.note_requested(now, mic.samples.len);
                    if (io.concurrent(
                        execute_interim,
                        .{ mic, app.gpa, io, root, snapshot, gen, now },
                    )) |fut| {
                        mic.interim_future = fut;
                    } else |_| {
                        app.gpa.free(snapshot);
                    }
                } else |_| {}
            }
        }
        return hud_changed;
    }
    mic.stop();
    mic.interim.clear(app.gpa);
    composer.reset_voice_hud();
    if (mic.samples.len == 0) return mic.fail(app, now, "No audio was recorded.");
    const root = home orelse return mic.fail(app, now, "Cannot locate local voice models.");
    mic.future = io.concurrent(execute, .{ mic, app.gpa, io, root, now }) catch
        return mic.fail(app, now, "Could not start transcription.");
    composer.voice = .decoding;
    return true;
}
