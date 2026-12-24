//! The headless runner: `ymir --headless SCRIPT [-c | --new | --session ID] [--fixture FILE]
//! [FOLDER]` draws the app offscreen (no window on the desktop, no focus taken) and plays a
//! script (`gui.headless`): the user's input as ymui events, the agent's lines as wire session
//! events, and checks on the drawn texts of the last frame. It exits 1 when a command fails.
//!
//! The agent is scripted: the runner is the app's link. It does what a frame asks
//! (`App.take_intent`) without a host, logs each request as the agent command it stands for
//! (`agent-expect` reads the log), and turns each `agent {...}` line into the wire lines a host
//! would send (`headless_agent.Translator`), which the app reads with the client's decoder and
//! `link.apply`, as it reads a host's. `--fixture FILE` gives it the host's sessions to start
//! with (`gui.headless_fixture`). Sibling files `state.json` and `changes.patch` can set the
//! initial GUI state and the scripted host's answer to `vcs/diff`.
//! `--backends FILE` gives the agent backends of the launch session
//! (`Backends`).

const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");
const qa_audit = @import("qa_audit");
const titan = @import("titan");

const headless = gui.headless;
const layout_lint = titan.testing.lint;
const query = titan.testing.query;
const agent = gui.headless_agent;
const Renderer = gui.window.Renderer;
const App = ymir_app.App;
const link = ymir_app.link;
const ProviderUsage = ymir_app.ProviderUsage;
const usage_wire = ymir_client.provider_usage;
const card_file = ymir_app.card;
const toasts = ymir_app.toasts;
const rich_export = @import("rich_export.zig");
const wire = ymir_client.wire;
const discover = ymir_client.discover;
const Client = ymir_client.Client;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Rect = ymui.metrics.Rect;
const Point = ymui.metrics.Point;
const Icon = ymui.command.Icon;
const Script = headless.Script;
const Target = headless.Target;
const CommandType = agent.CommandType;
const log = std.log.scoped(.headless);

pub const Options = struct {
    script: []const u8,
    folder: []const u8 = ".",
    startup: @import("startup.zig").Session = .normal,
    /// `--fixture FILE`: the host's sessions the script starts with (`gui.headless_fixture`).
    fixture: ?[]const u8 = null,
    /// `--backends FILE`: the launch session's agent backends (`Backends`), with a fixture.
    backends: ?[]const u8 = null,
    display: gui.settings.Display = .{},
    paint_mode: gui.window.PaintMode = .cached,
    /// `YMIR_HEADLESS_REAL=1`: the app talks to the real host (started for the folder when
    /// none listens), whose agents run on the model the environment names.
    real: bool = false,
    /// The state directory override and, with the real host, its socket path.
    environ_map: *const std.process.Environ.Map,
    /// Optional offset applied only when running on the real clock (tests virtual clock isolation).
    real_clock_offset_ms: u64 = 0,
};

const HostConnection = @import("HostConnection.zig");
const StorageJob = @import("StorageJob.zig");

/// The project folder's real path.
const PATH_BYTES_MAX = 4096;
/// The project id of the real host.
const PROJECT_ID_BYTES_MAX = 256;

/// The texts one frame may draw; more are left out of the targets.
const TEXTS_MAX = 50_000;
/// The text bytes one frame keeps for the targets.
const TEXT_BYTES_MAX = 16 << 20;
/// The clipboard keeps this much of a copy.
const CLIPBOARD_BYTES_MAX = 16 << 20;
/// A paste from a file reads at most this much.
const PASTE_FILE_BYTES_MAX = 8 << 20;
/// The commands the app sent the agent that the log keeps.
const SENT_MAX = 10_000;
/// The pause between the frames of a wait: about 60 frames a second.
const POLL_MS = 16;
/// The pause between the frames of a settle.
const SETTLE_POLL_MS = 4;
/// The longest wait for one worker job (an image read and decode, a Storage walk) in a
/// scripted step.
const JOB_TIMEOUT_MS = 10_000;
/// Starting virtual clock for scripted runs: above zero so `0` keeps its unset meaning in timers.
const VIRTUAL_CLOCK_START_MS: u64 = 1_000_000;
/// The free bytes that a run with no real host reads: no warning, and the same frame on each
/// machine.
const SCRIPT_DISK_FREE: u64 = 100 << 30;

/// The free bytes that the app reads before the first command; null: the size of the volume.
/// A `disk-free` on the first line acts here, because the low disk notice stays when it is shown
/// and the first frames come before the script starts.
fn first_disk_free(script: *const headless.Script, real: bool) ?u64 {
    const commands = script.entries.items(.command);
    if (commands.len > 0 and commands[0] == .disk_free) {
        return @as(u64, commands[0].disk_free) << 30;
    }
    return if (real) null else SCRIPT_DISK_FREE;
}

test "headless run: a real run reads the volume unless its script starts with disk-free" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { source: []const u8, scripted: ?u64, real: ?u64 }{
        .{ .source = "size 800 600", .scripted = SCRIPT_DISK_FREE, .real = null },
        .{ .source = "size 800 600\ndisk-free 14", .scripted = SCRIPT_DISK_FREE, .real = null },
        .{ .source = "# note\ndisk-free 14\nquit", .scripted = 14 << 30, .real = 14 << 30 },
        .{ .source = "", .scripted = SCRIPT_DISK_FREE, .real = null },
    };
    for (cases) |case| {
        var diagnostics: headless.Diagnostics = .{};
        var script = try headless.parse(gpa, std.testing.io, case.source, "", &diagnostics);
        defer script.deinit(gpa);
        try std.testing.expectEqual(case.scripted, first_disk_free(&script, false));
        try std.testing.expectEqual(case.real, first_disk_free(&script, true));
    }
}
/// The frames a settle runs before SETTLE_MS can end it: the frame that takes the input, the
/// frame that draws its result and a redo. A Debug frame over the Settings modal can take
/// longer than SETTLE_MS, and the drawn frame must still show what the input changed.
const SETTLE_FRAMES_MIN = 3;
/// The Tab stops of one `expect-tab-walk`.
const TAB_STOPS_MAX = 1024;
/// The steps of a drag between its press and its release.
const DRAG_STEPS = 8;
/// The longest failure message.
const MESSAGE_BYTES_MAX = 1024;
/// The largest side of the offscreen target in physical pixels: a frame may be taller than a
/// PNG side (`gui.png.SIDE_MAX`), which a shot checks for its own area.
const SURFACE_SIDE_MAX = 16384;
/// The host the scripted link plays: a host of the app's own build.
const SCRIPTED_HOST: wire.ServerInfo = .{
    .name = "ymir-server",
    .version = "scripted",
    .build = ymir_client.client.BUILD_ID,
};
/// The scripted agent's normal catalog. A response or backend fixture takes precedence.
const SCRIPTED_MODELS: []const wire.ModelInfo = &.{
    .{ .provider = "fake", .id = "fake-model", .name = "Fake Model" },
    .{ .provider = "fake", .id = "fake-model-2", .name = "Fake Model" },
    .{ .provider = "fake", .id = "fake-mini", .name = "Fake Mini" },
    .{ .provider = "other", .id = "other-large", .name = "Other Large" },
    .{ .provider = "other", .id = "other-small", .name = "Other Small" },
};

/// Built-in provider descriptors served by the scripted link for Settings > Providers.
const SCRIPTED_PROVIDERS = [_]wire.ProviderInfo{
    .{
        .id = "claude-subscription",
        .name = "Claude Subscription",
        .key_env = "YMIR_CLAUDE_ACCESS_TOKEN",
        .verify = false,
    },
    .{ .id = "anthropic", .name = "Anthropic", .key_env = "ANTHROPIC_API_KEY", .verify = true },
    .{ .id = "openai", .name = "OpenAI", .key_env = "OPENAI_API_KEY", .verify = true },
    .{ .id = "openai-chatgpt", .name = "ChatGPT", .sign_in = true, .verify = false },
    .{ .id = "google", .name = "Google AI Studio", .key_env = "GEMINI_API_KEY", .verify = true },
    .{ .id = "deepseek", .name = "DeepSeek", .key_env = "DEEPSEEK_API_KEY", .verify = true },
    .{ .id = "mistral", .name = "Mistral", .key_env = "MISTRAL_API_KEY", .verify = true },
    .{ .id = "zai", .name = "Z.ai Coding Plan", .key_env = "ZAI_API_KEY", .verify = false },
    .{ .id = "zai-api", .name = "Z.ai API", .key_env = "ZAI_GENERAL_API_KEY", .verify = false },
};

/// Settings served by the scripted link. The setting choices stay in the app.
const SCRIPTED_SETTINGS = settings: {
    @setEvalBranchQuota(2000);
    const settings = ymir_app.status.SETTINGS;
    var entries: [settings.len + 4]wire.SettingSchema = undefined;
    entries[0] = .{ .key = "model", .type = .string, .scopes = &.{.session} };
    entries[1] = .{ .key = "fallback", .type = .string, .scopes = &.{.session} };
    entries[2] = .{ .key = "context", .type = .object, .scopes = &.{.global} };
    entries[3] = .{ .key = "tools_mode_models", .type = .object, .scopes = &.{.global} };
    const Key = enum { codemode_preferred, search, tools_mode };
    for (settings, entries[4..]) |setting, *entry| {
        const key = std.meta.stringToEnum(Key, setting.key);
        entry.* = .{
            .key = setting.key,
            .type = switch (setting.type) {
                .string => .string,
                .boolean => .boolean,
            },
            .scopes = switch (key orelse .search) {
                .tools_mode => &.{ .global, .session },
                else => &.{.session},
            },
            .default = if (key) |known| switch (known) {
                .codemode_preferred => .{ .bool = true },
                .search => .{ .string = "fff" },
                .tools_mode => .{ .string = "all" },
            } else .null,
        };
    }
    break :settings entries;
};

/// The build id `host-build` gives the app.
const BUILD_ID_BYTES_MAX = 64;
/// The session the scripted link opens; a new session takes the next number.
const SESSION_PREFIX = "s_headless_";
const SESSION_ID_BYTES_MAX = 64;
const SESSIONS_MAX = 64;
/// The wire lines one scripted session keeps for its next open.
const SESSION_LINES_BYTES_MAX = 16 << 20;
/// The title bytes the scripted sessions keep, all updates together.
const TITLES_BYTES_MAX = 1 << 20;

/// The ymui icon of each script icon name; `.none`: the GUI does not draw it.
const icon_table = table: {
    const names = @typeInfo(headless.IconId).@"enum".field_names;
    var result: [names.len]Icon = undefined;
    for (names, 0..) |name, index| {
        const id: headless.IconId = @field(headless.IconId, name);
        result[index] = switch (id) {
            .x => .close,
            .list => .menu,
            .ellipsis => .more,
            .maximize_2 => .expand,
            .refresh_cw => .refresh,
            .chevrons_down_up => .collapse_all,
            .chevrons_up_down => .expand_all,
            .rows_3 => .stacked,
            .columns_2 => .split,
            .text_wrap => .wrap,
            .pilcrow => .whitespace,
            .folder_tree => .tree,
            else => if (@hasField(Icon, name)) @field(Icon, name) else .none,
        };
    }
    break :table result;
};

fn icon_of(id: headless.IconId) Icon {
    return icon_table[@backingInt(id)];
}

/// The script name of a ymui icon, or null.
fn icon_id_of(icon: Icon) ?headless.IconId {
    for (icon_table, 0..) |item, index| {
        if (item == icon and icon != .none) return @fromBackingInt(@as(u8, @intCast(index)));
    }
    return null;
}

const TextRecord = struct {
    box: Rect,
    role: ymui.metrics.TextRole,
    color: ymui.command.Rgba,
    icon: Icon,
    file_icon: ?ymui.command.FileIcon = null,
    start: u32,
    len: u32,
};

fn dump_text_label(
    out: *Writer,
    drawn: []const u8,
    icon: Icon,
    file_icon: ?ymui.command.FileIcon,
) Writer.Error!void {
    if (file_icon) |fi| {
        try out.print("\"<FileIcon:{t}>\"", .{fi});
    } else if (icon == .none) {
        try out.print("{f}", .{std.json.fmt(drawn, .{})});
    } else if (icon_id_of(icon)) |id| {
        try out.print("\"{f}\"", .{id});
    } else {
        try out.print("\"<{t}>\"", .{icon});
    }
}

/// The offscreen renderer with the script's events, its own clipboard, and a record of the
/// texts of the last frame for the targets.
const Screen = struct {
    inner: Renderer,
    gpa: Allocator,
    input: ymui.sim.InputDriver = .empty,
    clipboard: std.ArrayList(u8) = .empty,
    texts: std.MultiArrayList(TextRecord) = .empty,
    text_bytes: std.ArrayList(u8) = .empty,
    /// The texts top to bottom, then left to right: indices into `texts`.
    order: std.ArrayList(u32) = .empty,
    /// The app's clock: real time plus the skew that `advance` added for a real host, or a
    /// virtual clock for a scripted run.
    clock: ymui.sim.VirtualClock = .at_ms(VIRTUAL_CLOCK_START_MS),
    /// `window hide`: the frames draw nothing until `window show`.
    hidden: bool = false,
    /// The IME area of the last frame's caret, as the window sends it; null: no caret.
    ime: ?gui.input.ImeArea = null,

    pub const support_mouse = true;
    pub const support_hover = true;
    pub const support_ime_rect = true;

    fn deinit(screen: *Screen) void {
        screen.input.deinit(screen.gpa);
        screen.clipboard.deinit(screen.gpa);
        screen.texts.deinit(screen.gpa);
        screen.text_bytes.deinit(screen.gpa);
        screen.order.deinit(screen.gpa);
        screen.inner.deinit();
    }

    pub fn metrics(screen: *Screen) ymui.Metrics {
        return screen.inner.metrics();
    }

    pub fn measure_text(
        screen: *Screen,
        role: ymui.metrics.TextRole,
        text: []const u8,
    ) ymui.metrics.Size {
        return screen.inner.measure_text(role, text);
    }

    pub fn measure_label(
        screen: *Screen,
        kind: ymui.metrics.LabelType,
        text: []const u8,
    ) ymui.metrics.Size {
        return screen.inner.measure_label(kind, text);
    }

    pub fn cap_ink(
        screen: *const Screen,
        kind: ymui.metrics.LabelType,
        slot: ymui.metrics.Rect,
    ) ?ymui.context.InkBand {
        return screen.inner.cap_ink(kind, slot);
    }

    pub fn measure_generation(screen: *const Screen) u32 {
        return screen.inner.measure_generation();
    }

    pub fn begin_frame(screen: *Screen) !void {
        try screen.inner.begin_frame();
    }

    /// A hidden window draws nothing: no text is on screen.
    pub fn end_frame(screen: *Screen, frame: *const ymui.Frame) !void {
        if (screen.hidden) {
            screen.texts.clearRetainingCapacity();
            screen.text_bytes.clearRetainingCapacity();
            screen.order.clearRetainingCapacity();
        } else {
            try screen.inner.end_frame(frame);
            try screen.record(frame);
            screen.ime = if (frame.extras.caret) |caret|
                gui.input.ime_area(caret.box, screen.inner.scale.logical)
            else
                null;
        }
        screen.input.clear_frame();
    }

    /// The app's clock: the virtual value for a scripted run, or real time plus the skew.
    pub fn now_ms(screen: *const Screen) u64 {
        return switch (screen.clock.mode) {
            .real => screen.clock.read_ms(screen.inner.now_ms()),
            .virtual => screen.clock.now_ms(),
        };
    }

    fn advance(screen: *Screen, ms: u64) void {
        screen.clock.advance_ms(ms);
    }

    pub fn events(screen: *const Screen) *const ymui.EventList {
        return &screen.input.events;
    }

    pub fn wait(_: *Screen, _: ?u32, _: []const u32) ymui.renderer.Wake {
        return .timeout;
    }

    pub fn clipboard_set(screen: *Screen, text: []const u8) ymui.CopyError!void {
        if (text.len > CLIPBOARD_BYTES_MAX) return error.ClipboardTooLarge;
        screen.clipboard.clearRetainingCapacity();
        try screen.clipboard.appendSlice(screen.gpa, text);
    }

    pub fn title_set(screen: *Screen, text: []const u8) void {
        screen.inner.title_set(text);
    }

    fn text_of(screen: *const Screen, index: u32) []const u8 {
        const start = screen.texts.items(.start)[index];
        const len = screen.texts.items(.len)[index];
        return screen.text_bytes.items[start..][0..len];
    }

    fn record(screen: *Screen, frame: *const ymui.Frame) error{OutOfMemory}!void {
        screen.texts.clearRetainingCapacity();
        screen.text_bytes.clearRetainingCapacity();
        screen.order.clearRetainingCapacity();
        for (frame.commands) |*command| {
            const payload = switch (command.kind) {
                .text => |payload| payload,
                else => continue,
            };
            if (screen.texts.len >= TEXTS_MAX) break;
            const bytes = frame.bytes(payload.text);
            if (bytes.len > TEXT_BYTES_MAX - screen.text_bytes.items.len) break;
            const data: ymui.command.UserData =
                if (frame.user_data(command)) |item| item.* else .{};
            const start: u32 = @intCast(screen.text_bytes.items.len);
            try screen.text_bytes.appendSlice(screen.gpa, bytes);
            try screen.texts.append(screen.gpa, .{
                .box = command.box,
                .role = data.role,
                .color = payload.color,
                // File-type artwork is not the toolbar glyph that supplies its size.
                .icon = if (data.file_icon == null) data.icon else .none,
                .file_icon = data.file_icon,
                .start = start,
                .len = @intCast(bytes.len),
            });
            try screen.order.append(screen.gpa, @intCast(screen.texts.len - 1));
        }
        const boxes = screen.texts.items(.box);
        std.mem.sort(u32, screen.order.items, boxes, struct {
            fn less(items: []const Rect, a: u32, b: u32) bool {
                if (items[a].y != items[b].y) return items[a].y < items[b].y;
                return items[a].x < items[b].x;
            }
        }.less);
    }
};

const Match = enum { none, contains, equal };

/// One command the app sent the agent, as the agent's JSON line.
const Sent = struct {
    command: CommandType,
    start: u32,
    len: u32,
    consumed: bool = false,
};

const Failure = error{Failed};

/// One session of the scripted link. Its translator and the wire lines it got stay while
/// another session is open: a line to it lands off screen, and its timeline loads again from
/// the lines when it opens. The launch's session is lazy: the sidebar lists it once it starts
/// (its first prompt, its first agent line or `agent-start`).
const ScriptedSession = struct {
    id: [SESSION_ID_BYTES_MAX]u8,
    id_len: u8,
    started: bool,
    /// Side session (`/btw`): kept out of the sidebar's session list.
    side: bool = false,
    status: wire.SessionStatus,
    mode: ymir_app.status.Mode = .auto,
    /// The last title a `session.updated` gave, in `Runner.titles`; the sidebar lists it.
    title: headless.Span,
    translator: agent.Translator,
    lines: std.ArrayList(u8),
};

/// `--backends FILE`: the agent backends of the launch session, as a host serves a cold
/// claude-code session (a builder writes the file: `tools/gate/headless_fixture.zig`). The session
/// runs Claude Code. Until its first prompt it lists `claude_code` and `subscription`; a session
/// pick of a `subscription` model moves it to the native agent, as the host's settings/write
/// does (the server runner's `move_on_pick`), and Claude Code gets no `set_model`. The native
/// agent then lists `native` and reports `native_model`, the model it opens with.
const Backends = struct {
    claude_code: []const wire.ModelInfo,
    subscription: []const wire.ModelInfo,
    native: []const wire.ModelInfo,
    native_model: wire.ModelInfo,
};

/// Where the launch session's turns run, with `Backends`.
const Backend = enum {
    /// Claude Code, before the first prompt: a subscription pick moves the session.
    claude_code_cold,
    claude_code,
    native,
};

/// The largest `--backends` file.
const BACKENDS_BYTES_MAX = 1 << 20;

/// The models of a `get_available_models` response's data (`{"models":[...]}`); data that is
/// not that shape lists none.
fn models_of(arena: Allocator, data: []const u8) Allocator.Error!wire.ModelListResult {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    return std.json.parseFromSliceLeaky(wire.ModelListResult, arena, data, options) catch |err|
        switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => .{},
        };
}

test {
    _ = @import("ImageJobs.zig");
    _ = @import("StorageJob.zig");
}

test "headless run: a get_available_models response lists its models; other data lists none" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data =
        \\{"models":[{"provider":"claude-subscription","id":"claude-fable-5-1",
        \\"name":"Claude Fable 5.1","contextWindow":1000000},
        \\{"provider":"zai","id":"glm-5.3","name":"GLM 5.3"}]}
    ;
    const listed = try models_of(arena, data);
    try std.testing.expectEqual(2, listed.models.len);
    try std.testing.expectEqualStrings("claude-subscription", listed.models[0].provider);
    try std.testing.expectEqualStrings("claude-fable-5-1", listed.models[0].id);
    try std.testing.expectEqualStrings("Claude Fable 5.1", listed.models[0].name);
    try std.testing.expectEqualStrings("GLM 5.3", listed.models[1].name);
    try std.testing.expectEqual(0, (try models_of(arena, "[1,2]")).models.len);
    try std.testing.expectEqual(0, (try models_of(arena, "{\"models\":7}")).models.len);
}

/// The commands and skills of a `get_commands` response's data (`{"commands":[...]}`): a
/// command whose source is `skill` is a skill, named without its `skill:` prefix. Data that is
/// not that shape lists none.
const CollectedCommands = struct {
    commands: []const wire.CommandInfo = &.{},
    skills: []wire.SkillInfo = &.{},
};

fn commands_of(arena: Allocator, data: []const u8) Allocator.Error!CollectedCommands {
    const Listed = struct {
        commands: []const struct {
            name: []const u8,
            description: []const u8 = "",
            source: []const u8 = "",
        } = &.{},
    };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const listed = std.json.parseFromSliceLeaky(Listed, arena, data, options) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{},
        };
    var commands: std.ArrayList(wire.CommandInfo) = .empty;
    var skills: std.ArrayList(wire.SkillInfo) = .empty;
    for (listed.commands) |command| {
        if (std.mem.eql(u8, command.source, "skill")) {
            const prefix = "skill:";
            const name = if (std.mem.startsWith(u8, command.name, prefix))
                command.name[prefix.len..]
            else
                command.name;
            try skills.append(arena, .{ .name = name, .description = command.description });
        } else {
            try commands.append(arena, .{
                .name = command.name,
                .description = command.description,
                .source = command.source,
            });
        }
    }
    return .{ .commands = commands.items, .skills = skills.items };
}

test "headless run: a get_commands response lists its commands and its skills" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data =
        \\{"commands":[{"name":"ymir-mode","source":"extension","description":"mode"},
        \\{"name":"skill:pdf","source":"skill","description":"PDF files"}]}
    ;
    const listed = try commands_of(arena, data);
    try std.testing.expectEqual(1, listed.commands.len);
    try std.testing.expectEqualStrings("ymir-mode", listed.commands[0].name);
    try std.testing.expectEqual(1, listed.skills.len);
    try std.testing.expectEqualStrings("pdf", listed.skills[0].name);
    try std.testing.expectEqualStrings("PDF files", listed.skills[0].description);
    try std.testing.expectEqual(0, (try commands_of(arena, "[1]")).skills.len);
}

// no reference test: git grep -n 'FileIcon' a0301b53d -- 'src/*_test.odin' finds none.
test "headless run: dump emits FileIcon tag instead of fallback glyph when file_icon is set" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var texts: std.MultiArrayList(TextRecord) = .empty;
    defer texts.deinit(std.testing.allocator);
    try texts.append(std.testing.allocator, .{
        .box = .{ .x = 1, .y = 2, .width = 14, .height = 14 },
        .role = .ui,
        .color = .{ .r = 255, .g = 255, .b = 255, .a = 255 },
        .icon = .none,
        .start = 0,
        .len = 3,
    });
    // Record with file_icon set must format as "<FileIcon:zig>", not the fallback glyph.
    var rec = texts.get(0);
    _ = &rec;
    try dump_text_label(&out.writer, "\xe2\x96\xaf", .none, .zig);
    try std.testing.expectEqualStrings("\"<FileIcon:zig>\"", out.written());
}

test "headless run: Compress sends the silent prompt only for an open session" {
    const gpa = std.testing.allocator;
    var app: App = .init(gpa);
    defer app.deinit();
    var runner: Runner = .{
        .gpa = gpa,
        .io = std.testing.io,
        .app = &app,
        .arena_state = .init(gpa),
        .frame_arena = .init(gpa),
        .project_root = "",
        .state_dir = null,
        .out = undefined,
        .screen = undefined,
        .ctx = undefined,
        .script = undefined,
        .github = undefined,
        .options = undefined,
    };
    defer runner.deinit();
    app.intent = .compress;
    try std.testing.expectEqual(null, (try runner.log_intent()).command);
    try app.set_current("s_1");
    app.composer.set_text("my draft");
    try std.testing.expectEqual(.prompt, (try runner.log_intent()).command);
    try std.testing.expectEqualStrings(
        \\{"type":"prompt","message":"/compact"}
    , runner.sent_text(0));
    try std.testing.expectEqualStrings("my draft", app.composer.text());
}

/// The most places that `place-watch` keeps at a time.
const PLACES_MAX = 4;

/// Where the topmost drawn text with `needle` is, and what the frames since then drew there.
const WatchedPlace = struct {
    needle: headless.Span,
    tolerance: f32,
    start: Spot,
    last: Spot,
    /// Runs of frames that drew the place again after a frame without it.
    returns: u32 = 0,
    drawn: bool = true,
    moved: bool = false,

    const SPOT_BYTES_MAX = 48;

    const Spot = struct {
        text: [SPOT_BYTES_MAX]u8,
        len: u8,
        y: f32,

        fn same(a: *const Spot, b: *const Spot, tolerance: f32) bool {
            return @abs(a.y - b.y) <= tolerance and
                std.mem.eql(u8, a.text[0..a.len], b.text[0..b.len]);
        }

        fn of(screen: *const Screen, needle: []const u8) ?Spot {
            var top: ?u32 = null;
            const boxes = screen.texts.items(.box);
            for (screen.order.items) |index| {
                if (std.mem.find(u8, screen.text_of(index), needle) == null) continue;
                if (top == null or boxes[index].y < boxes[top.?].y) top = index;
            }
            const index = top orelse return null;
            const drawn = screen.text_of(index);
            var spot: Spot = .{
                .text = undefined,
                .len = @intCast(@min(drawn.len, SPOT_BYTES_MAX)),
                .y = boxes[index].y,
            };
            @memcpy(spot.text[0..spot.len], drawn[0..spot.len]);
            return spot;
        }
    };
};

const Runner = struct {
    gpa: Allocator,
    io: std.Io,
    out: *Writer,
    err_out: ?*Writer = null,
    script: *const Script,
    screen: *Screen,
    ctx: *ymui.Context,
    app: *App,
    arena_state: std.heap.ArenaAllocator,
    /// `nodes` and `lint` live here until the next frame that writes them.
    frame_arena: std.heap.ArenaAllocator,
    /// The elements of the last frame, when `script.roles` is set.
    nodes: query.FrameSnapshot = .empty,
    /// The next frame fills `lint`.
    linting: bool = false,
    lint: ?layout_lint.Report = null,
    options: Options,
    state_dir: ?std.Io.Dir,
    /// The project folder's real path: a rich block export goes under it.
    project_root: []const u8,
    github: ymir_app.GitHubSource,
    terminals: @import("TerminalRuntime.zig") = .{},
    image_jobs: @import("ImageJobs.zig") = .{},
    storage_job: ?StorageJob = null,
    width: f32 = headless.SIZE_WIDTH,
    height: f32 = headless.SIZE_HEIGHT,
    density: f32 = headless.DENSITY,
    held: headless.Mods = .none,
    scripted: std.MultiArrayList(ScriptedSession) = .empty,
    sent: std.MultiArrayList(Sent) = .empty,
    sent_bytes: std.ArrayList(u8) = .empty,
    titles: std.ArrayList(u8) = .empty,
    /// The error text of the next command of each type (`agent-fail`).
    fails: std.EnumArray(CommandType, ?headless.Span) = .initFill(null),
    message: [MESSAGE_BYTES_MAX]u8 = undefined,
    message_len: u32 = 0,
    quit: bool = false,
    /// The real host (`YMIR_HEADLESS_REAL=1`); null: the scripted agent.
    real: ?*HostConnection = null,
    /// The event of the last successful `get_available_models` response: the fake's palette
    /// lists its models. Null: none came.
    models_event: ?u32 = null,
    /// The event of the last successful `get_commands` response: the fake's palette and skills
    /// menu list its commands and skills. Null: none came.
    commands_event: ?u32 = null,
    /// The session the run starts in, when no startup flag names one.
    launch: ?u32 = null,
    /// `--backends`: the launch session's agent backends; null: none.
    backends: ?std.json.Parsed(Backends) = null,
    /// Sibling `host.json` beside `--fixture FILE`: scripted replies for subagents, plans, diffs
    /// and cleanup.
    host_state: ?std.json.Parsed(gui.headless_fixture.HostState) = null,
    resolved_cleanup: std.ArrayList([]const u8) = .empty,
    resumed_subagents: std.ArrayList([]const u8) = .empty,
    paused_subagents: std.ArrayList([]const u8) = .empty,
    subagent_models: std.ArrayList(SubagentModelOverride) = .empty,
    project_patch: ?[]const u8 = null,
    /// The error text of the next read of the Git diff (`diff-fail`).
    diff_fail: ?headless.Span = null,
    files_host: ?struct { client: *Client, session: []const u8 } = null,
    backend: Backend = .claude_code_cold,
    usage_host: ?UsageHost = null,
    script_source: []const u8 = "",
    current_line: u32 = 0,
    simulated_host_build: [BUILD_ID_BYTES_MAX]u8 = undefined,
    simulated_host_build_len: u8 = 0,
    mic_result: ?headless.Span = null,
    simulated_host_wire: bool = false,
    /// The attention notices that the app gave the window.
    alerts: u32 = 0,
    /// The reads that `refuse-items` still has to refuse.
    items_refusals: u32 = 0,
    /// The places of `place-watch`; null: a free slot.
    places: [PLACES_MAX]?WatchedPlace = @splat(null),
    host_stale_active: bool = false,
    oracle_owner: [64]u8 = undefined,
    oracle_owner_len: u8 = 0,
    btw_seq: u32 = 0,
    scripted_provider_keys: [SCRIPTED_PROVIDERS.len]wire.KeySource = @splat(.none),
    scripted_custom_count: u8 = 0,
    scripted_custom_names: [8][64]u8 = undefined,
    scripted_custom_name_lens: [8]u8 = @splat(0),
    scripted_custom_urls: [8][256]u8 = undefined,
    scripted_custom_url_lens: [8]u16 = @splat(0),

    const SubagentModelOverride = struct {
        session: []const u8,
        model: ?[]const u8 = null,
        thinking: ?[]const u8 = null,
    };

    const UsageHost = struct {
        clock: ProviderUsage.Clock,
        client: Client,
        peer: std.Io.net.Stream,

        fn deinit(host: *UsageHost, io: std.Io) void {
            host.peer.close(io);
            host.client.deinit();
        }
    };

    fn deinit(runner: *Runner) void {
        runner.image_jobs.deinit(runner.gpa, runner.io);
        if (runner.storage_job) |*job| job.deinit(runner.io);
        runner.terminals.deinit(runner.gpa);
        if (runner.backends) |*parsed| parsed.deinit();
        if (runner.host_state) |*parsed| parsed.deinit();
        for (runner.resolved_cleanup.items) |id| runner.gpa.free(id);
        runner.resolved_cleanup.deinit(runner.gpa);
        for (runner.resumed_subagents.items) |id| runner.gpa.free(id);
        runner.resumed_subagents.deinit(runner.gpa);
        for (runner.paused_subagents.items) |id| runner.gpa.free(id);
        runner.paused_subagents.deinit(runner.gpa);
        for (runner.subagent_models.items) |entry| {
            runner.gpa.free(entry.session);
            if (entry.model) |m| runner.gpa.free(m);
            if (entry.thinking) |t| runner.gpa.free(t);
        }
        runner.subagent_models.deinit(runner.gpa);
        if (runner.usage_host) |*host| host.deinit(runner.io);
        if (runner.project_patch) |bytes| runner.gpa.free(bytes);
        const slice = runner.scripted.slice();
        for (slice.items(.translator), slice.items(.lines)) |*translator, *lines| {
            translator.deinit(runner.gpa);
            lines.deinit(runner.gpa);
        }
        runner.scripted.deinit(runner.gpa);
        runner.sent.deinit(runner.gpa);
        runner.sent_bytes.deinit(runner.gpa);
        runner.titles.deinit(runner.gpa);
        runner.frame_arena.deinit();
        runner.arena_state.deinit();
    }

    /// Ends the script with `message` as its failure line; a longer one keeps what fits.
    fn fail(runner: *Runner, message: []const u8) Failure {
        const len = @min(message.len, runner.message.len);
        @memmove(runner.message[0..len], message[0..len]);
        runner.message_len = @intCast(len);
        return error.Failed;
    }

    /// Memory for one command's failure line or sent line: freed at the next frame.
    fn scratch(runner: *Runner) Allocator {
        return runner.arena_state.allocator();
    }

    fn text(runner: *const Runner, span: headless.Span) []const u8 {
        return runner.script.text(span);
    }

    /// The runner's clock for waits and settles: virtual in scripted runs, real with a real host.
    fn now_ms(runner: *const Runner) u64 {
        return switch (runner.screen.clock.mode) {
            .real => runner.screen.inner.now_ms(),
            .virtual => runner.screen.clock.now_ms(),
        };
    }

    /// True when live external work needs wall time during a scripted wait.
    fn real_work_pending(runner: *const Runner) bool {
        if (runner.real != null) return true;
        if (runner.terminals.running()) return true;
        if (runner.usage_host != null) return true;
        return false;
    }

    fn sleep(runner: *Runner, ms: u32) !void {
        if (runner.screen.clock.mode == .virtual) {
            runner.screen.advance(ms);
            if (!runner.real_work_pending()) return;
        }
        try runner.io.sleep(.fromMilliseconds(ms), .awake);
    }

    // Sessions of the scripted link.

    fn scripted_id(runner: *const Runner, index: u32) []const u8 {
        const slice = runner.scripted.slice();
        return slice.items(.id)[index][0..slice.items(.id_len)[index]];
    }

    /// The scripted session named `id`, or null.
    fn scripted_find(runner: *const Runner, id: []const u8) ?u32 {
        for (0..runner.scripted.len) |index| {
            if (std.mem.eql(u8, runner.scripted_id(@intCast(index)), id)) return @intCast(index);
        }
        return null;
    }

    /// The first scripted session whose id holds `part`, open or off screen.
    fn scripted_holding(runner: *const Runner, part: []const u8) ?u32 {
        for (0..runner.scripted.len) |index| {
            const id = runner.scripted_id(@intCast(index));
            if (std.mem.find(u8, id, part) != null) return @intCast(index);
        }
        return null;
    }

    /// Lists project files via the files host and merges tracked/unignored git dotfiles.
    fn list_project_paths(
        runner: *Runner,
        arena: Allocator,
        client: *Client,
        session: []const u8,
    ) !void {
        const app = runner.app;
        if (app.files.result != .loading) return;
        const paths_max: u32 = @intCast(app.files.ends.len - 1);
        const result = client.call(arena, .@"x-ymir/files/find", .{
            .session = session,
            .query = "",
            .limit = paths_max,
        }) catch |err| {
            app.files.result = .{ .failed = if (err == error.Remote) .refused else .unavailable };
            return err;
        };
        var paths: std.ArrayList([]const u8) = .empty;
        try paths.ensureTotalCapacity(arena, result.paths.len);
        var seen: std.hash_map.String(void) = .empty;
        for (result.paths) |p| {
            try paths.append(arena, p);
            try seen.put(arena, p, {});
        }
        const cmd = std.process.run(arena, runner.io, .{
            .argv = &.{ "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard" },
            .cwd = .{ .path = runner.project_root },
            .stdout_limit = .limited(256 * 1024),
            .stderr_limit = .limited(16 * 1024),
        }) catch null;
        if (cmd) |ran| {
            if (ran.term == .exited and ran.term.exited == 0) {
                var root_dir = std.Io.Dir.cwd().openDir(runner.io, runner.project_root, .{}) catch null;
                defer if (root_dir) |*d| d.close(runner.io);
                var it = std.mem.splitScalar(u8, ran.stdout, 0);
                while (it.next()) |entry| {
                    if (entry.len == 0) continue;
                    if (std.mem.eql(u8, entry, ".git") or
                        std.mem.startsWith(u8, entry, ".git/") or
                        std.mem.startsWith(u8, entry, ".ymir/")) continue;
                    if (seen.contains(entry)) continue;
                    if (root_dir) |d| {
                        const stat = d.statFile(runner.io, entry, .{}) catch continue;
                        if (stat.kind != .file) continue;
                    }
                    if (paths.items.len >= paths_max) break;
                    try paths.append(arena, entry);
                    try seen.put(arena, entry, {});
                }
            }
        }
        app.files.receive(paths.items);
    }

    /// The open scripted session, or null.
    fn scripted_current(runner: *const Runner) ?u32 {
        return runner.scripted_find(runner.app.current() orelse return null);
    }

    /// Adds a session to the scripted link; a `started` one is listed at once.
    fn scripted_add(runner: *Runner, id: []const u8, started: bool) !u32 {
        if (runner.scripted.len >= SESSIONS_MAX) return runner.fail("too many sessions");
        if (id.len == 0 or id.len > SESSION_ID_BYTES_MAX) {
            return runner.fail(std.fmt.comptimePrint(
                "a session id has 1 to {d} bytes",
                .{SESSION_ID_BYTES_MAX},
            ));
        }
        var session: ScriptedSession = .{
            .id = undefined,
            .id_len = @intCast(id.len),
            .started = started,
            .status = .idle,
            .title = .empty,
            .translator = .{},
            .lines = .empty,
        };
        @memcpy(session.id[0..id.len], id);
        try runner.scripted.append(runner.gpa, session);
        if (started) try runner.list_sessions();
        return @intCast(runner.scripted.len - 1);
    }

    /// The started sessions in the sidebar, the newest first.
    fn list_sessions(runner: *Runner) !void {
        const arena = runner.arena_state.allocator();
        const summaries = try arena.alloc(wire.SessionSummary, runner.scripted.len);
        const started = runner.scripted.items(.started);
        const sides = runner.scripted.items(.side);
        const statuses = runner.scripted.items(.status);
        const titles = runner.scripted.items(.title);
        var listed: usize = 0;
        var index = runner.scripted.len;
        while (index > 0) {
            index -= 1;
            if (!started[index] or sides[index]) continue;
            const id = runner.scripted_id(@intCast(index));
            const title = runner.titles.items[titles[index].start..][0..titles[index].len];
            summaries[listed] = .{ .id = id, .title = title, .status = statuses[index] };
            listed += 1;
        }
        try runner.app.set_sessions(summaries[0..listed]);
        try runner.populate_background_rosters(arena, summaries[0..listed]);
    }

    /// Starts a lazy session, as its first prompt does: the sidebar lists it.
    fn start_session(runner: *Runner, index: u32) !void {
        const started = runner.scripted.items(.started);
        if (started[index]) return;
        started[index] = true;
        try runner.list_sessions();
        // The scripted host has made no model calls at launch. Report its initial stats once;
        // a later open replays this update before the session's subsequent events.
        const reply = .{
            .jsonrpc = "2.0",
            .method = "event",
            .params = .{
                .session = runner.scripted_id(index),
                .type = wire.EventType.@"stats.updated",
                .data = .{ .context_window = 0, .cost = 0 },
            },
        };
        try runner.deliver(index, try runner.scratch().print("{f}\n", .{std.json.fmt(reply, .{})}));
    }

    /// A new session, started and open.
    fn new_session(runner: *Runner) !void {
        var buffer: [SESSION_ID_BYTES_MAX]u8 = undefined;
        const number = runner.scripted.len + 1;
        const id = std.fmt.bufPrint(&buffer, SESSION_PREFIX ++ "{d}", .{number}) catch unreachable;
        const index = try runner.scripted_add(id, false);
        try runner.start_session(index);
        try runner.open_session(index, .created);
    }

    /// Opens a scripted session: its timeline loads from the lines it got so far.
    fn open_session(runner: *Runner, index: u32, kind: ymir_app.app.SessionKind) !void {
        const arena = runner.arena_state.allocator();
        const id = try arena.dupe(u8, runner.scripted_id(index));
        const snapshot: wire.Snapshot = .{
            .snapshot_seq = 0,
            .session = .{ .id = id, .status = .idle, .last_seq = 0 },
        };
        try runner.app.timeline.load(arena, snapshot);
        try runner.app.switch_session(id, kind);
        runner.app.diff_pending = runner.project_patch != null or runner.has_subagent_diffs();
        // As the host's session/read: no model until the session's own lines set one.
        runner.app.take_setting(.{ .key = "model", .value = .null });
        runner.app.take_setting(.{ .key = "mode", .value = .{ .string = "auto" } });
        runner.app.take_setting(.{ .key = "sandbox", .value = .{ .string = "on" } });
        // Restore the draft after the retained prompts, as a full host snapshot does.
        const composer = &runner.app.composer;
        const has_draft = composer.editing == .none and
            std.mem.trim(u8, composer.text(), " \t\r\n").len != 0;
        if (has_draft) try composer.leave(runner.gpa, id);
        defer if (has_draft) composer.arrive(runner.gpa, id);
        if (runner.simulated_host_wire) {
            runner.app.host_status.state = .stale;
            runner.app.host_status.confirm = false;
            return;
        }
        try runner.load_session_subagents(arena, id);
        try runner.apply_lines(runner.scripted.items(.lines)[index].items);
        runner.app.restore_subagent_order();
        try runner.apply_scripted_plan(arena);
        if (runner.host_stale_active and runner.app.status.model_len == 0) {
            runner.app.take_setting(.{ .key = "model", .value = .{ .string = "fake/fake-model" } });
            runner.app.status.set_model_catalog(SCRIPTED_MODELS);
        }
        if (runner.simulated_host_build_len > 0) {
            runner.app.host_status.state = .stale;
            runner.app.host_status.confirm = false;
        }
    }

    /// Wire lines for scripted session `index`: kept for its next open and drawn when it is
    /// open. Its status in the sidebar follows them, also off screen.
    fn deliver(runner: *Runner, index: u32, lines: []const u8) !void {
        const kept = &runner.scripted.items(.lines)[index];
        if (lines.len > SESSION_LINES_BYTES_MAX - kept.items.len) {
            return runner.fail(std.fmt.comptimePrint(
                "a session got more than {d} bytes of agent lines",
                .{SESSION_LINES_BYTES_MAX},
            ));
        }
        try kept.appendSlice(runner.gpa, lines);
        try runner.take_updates(index, lines);
        const open = runner.scripted_current() orelse return;
        // Live lines, as the window's: a completed notice or failure comes as a toast.
        runner.app.toasts.live_ms = runner.screen.now_ms();
        if (open == index) try runner.apply_lines(lines);
    }

    /// The status and the title of each `session.updated` in `lines`, for session `index`: the
    /// sidebar lists them, as a host's list does.
    fn take_updates(runner: *Runner, index: u32, lines: []const u8) !void {
        const arena = runner.arena_state.allocator();
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        var rest = std.mem.splitScalar(u8, lines, '\n');
        while (rest.next()) |line| {
            if (line.len == 0) continue;
            const message = try runner.decode_line(line) orelse continue;
            const event = switch (message) {
                .event => |event| event,
                .request, .host_closing, .unknown => continue,
            };
            switch (event.type) {
                .@"session.updated" => {
                    const Data = wire.SessionUpdatedData;
                    const parsed = std.json.parseFromValueLeaky(Data, arena, event.data, options);
                    const data = parsed catch continue;
                    if (data.title) |title| try runner.set_title(index, title);
                    const status = data.status orelse continue;
                    runner.scripted.items(.status)[index] = status;
                    runner.app.set_status(runner.scripted_id(index), status);
                },
                .@"settings.updated" => {
                    const Data = wire.SettingsUpdatedData;
                    const parsed = std.json.parseFromValueLeaky(Data, arena, event.data, options);
                    const data = parsed catch continue;
                    const Key = enum { mode };
                    if (std.meta.stringToEnum(Key, data.key) != .mode) continue;
                    const setting = &ymir_app.status.SETTINGS[ymir_app.status.MODE_SETTING];
                    const mode_idx = ymir_app.status.value_index(setting, data.value) orelse
                        continue;
                    runner.scripted.items(.mode)[index] = @fromBackingInt(@intCast(mode_idx));
                },
                else => {},
            }
        }
    }

    fn set_title(runner: *Runner, index: u32, title: []const u8) !void {
        if (title.len > TITLES_BYTES_MAX - runner.titles.items.len) {
            return runner.fail(std.fmt.comptimePrint(
                "the sessions got more than {d} bytes of titles",
                .{TITLES_BYTES_MAX},
            ));
        }
        const start: u32 = @intCast(runner.titles.items.len);
        try runner.titles.appendSlice(runner.gpa, title);
        runner.scripted.items(.title)[index] = .{ .start = start, .len = @intCast(title.len) };
        if (runner.scripted.items(.started)[index]) try runner.list_sessions();
    }

    /// `--fixture FILE`: each line goes to its session, which is listed at once. A session's
    /// place in the list is where its first line comes: a later one is above, as in a host's
    /// list of the newest first. Its lines replay when it opens.
    fn load_fixture(runner: *Runner, path: []const u8) !void {
        const fixture = gui.headless_fixture;
        const limit: std.Io.Limit = .limited(fixture.FILE_BYTES_MAX);
        const read = std.Io.Dir.cwd().readFileAlloc(runner.io, path, runner.gpa, limit);
        const bytes = read catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return runner.fail(try runner.scratch().print(
                "fixture {s}: {t}",
                .{ path, err },
            )),
        };
        defer runner.gpa.free(bytes);
        var rest = std.mem.splitScalar(u8, bytes, '\n');
        var number: u32 = 0;
        while (rest.next()) |line| {
            number += 1;
            if (number > fixture.LINES_MAX) {
                return runner.fail(std.fmt.comptimePrint(
                    "a fixture has more than {d} lines",
                    .{fixture.LINES_MAX},
                ));
            }
            if (line.len == 0) continue;
            defer _ = runner.arena_state.reset(.retain_capacity);
            var unknown: []const u8 = "";
            const decoded = fixture.decode_line(runner.scratch(), line, &unknown);
            const kept = decoded catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |bad| return runner.fail(try runner.scratch().print(
                    "fixture {s}:{d}: {t} {s}",
                    .{ path, number, bad, unknown },
                )),
            };
            const index = runner.scripted_find(kept.session) orelse
                try runner.scripted_add(kept.session, true);
            try runner.deliver(index, try runner.scratch().print("{s}\n", .{line}));
        }
    }

    /// The host's state: sibling `host.json`, the sessions of `--fixture`, sibling
    /// `changes.patch` and the backends of `--backends`.
    fn load_host(runner: *Runner, fixture: []const u8, backends: ?[]const u8) !void {
        try runner.load_host_state(fixture);
        try runner.load_fixture(fixture);
        runner.project_patch = try runner.load_project_patch(fixture);
        if (backends) |path| try runner.load_backends(path);
    }

    fn load_host_state(runner: *Runner, fixture_path: []const u8) !void {
        const io = runner.io;
        const parent = std.fs.path.dirname(fixture_path) orelse ".";
        const dir = std.Io.Dir.cwd().openDir(io, parent, .{}) catch |err| {
            const message = try runner.scratch().print("host.json dir {s}: {t}", .{ parent, err });
            return runner.fail(message);
        };
        defer dir.close(io);
        const name = "host.json";
        const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err|
            switch (err) {
                error.FileNotFound => return,
                else => {
                    const message = try runner.scratch().print("host.json stat: {t}", .{err});
                    return runner.fail(message);
                },
            };
        if (stat.kind != .file or stat.size > gui.headless_fixture.HOST_BYTES_MAX) {
            return runner.fail("host.json: invalid or too large");
        }
        const file = dir.openFile(io, name, .{ .follow_symlinks = false }) catch |err|
            return runner.fail(try runner.scratch().print("host.json open: {t}", .{err}));
        defer file.close(io);
        const bytes = try runner.gpa.alloc(u8, @intCast(stat.size));
        defer runner.gpa.free(bytes);
        const read = file.readPositionalAll(io, bytes, 0) catch |err| {
            const message = try runner.scratch().print("host.json read: {t}", .{err});
            return runner.fail(message);
        };
        if (read != bytes.len) return runner.fail("host.json: short read");
        runner.host_state = gui.headless_fixture.parse_host_state(runner.gpa, bytes) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadHostState => return runner.fail("host.json: bad wire payload"),
            };
        if (runner.host_state.?.value.first_run) {
            runner.fill_scripted_providers(.list, "");
        }
    }
    fn string_listed(list: []const []const u8, needle: []const u8) bool {
        for (list) |item| {
            if (std.mem.eql(u8, item, needle)) return true;
        }
        return false;
    }

    fn append_unique_id(
        gpa: Allocator,
        list: *std.ArrayList([]const u8),
        id: []const u8,
    ) Allocator.Error!void {
        if (string_listed(list.items, id)) return;
        const copy = try gpa.dupe(u8, id);
        errdefer gpa.free(copy);
        try list.append(gpa, copy);
    }

    fn remove_id(gpa: Allocator, list: *std.ArrayList([]const u8), id: []const u8) void {
        var i: usize = 0;
        while (i < list.items.len) {
            if (std.mem.eql(u8, list.items[i], id)) {
                gpa.free(list.swapRemove(i));
            } else {
                i += 1;
            }
        }
    }

    fn apply_subagent_overrides(runner: *const Runner, info: wire.SubagentInfo) wire.SubagentInfo {
        var out = info;
        if (string_listed(runner.resolved_cleanup.items, info.session)) {
            out.needs_you = false;
            out.phase = "done";
            switch (ymir_app.subagent_activity.HeldBy.parse(out.held_by)) {
                .user => {
                    out.held_by = "";
                    out.held_reason = "";
                },
                .none, .global, .session, .tree, .orchestrator, .limit, .lock => {},
            }
        }
        if (string_listed(runner.paused_subagents.items, info.session)) {
            out.state = @tagName(ymir_app.subagent_tabs.State.sleeping);
            out.paused = true;
        } else if (string_listed(runner.resumed_subagents.items, info.session)) {
            out.state = @tagName(ymir_app.subagent_tabs.State.running);
            out.paused = false;
        }
        for (runner.subagent_models.items) |entry| {
            if (!std.mem.eql(u8, entry.session, info.session)) continue;
            if (entry.model) |model| out.model = model;
        }
        return out;
    }

    fn has_subagent_diffs(runner: *const Runner) bool {
        const state = if (runner.host_state) |*parsed| &parsed.value else return false;
        return state.subagent_diffs.len > 0;
    }

    fn find_subagent_session(
        runner: *const Runner,
        id: []const u8,
    ) ?gui.headless_fixture.SubagentSession {
        const state = if (runner.host_state) |*parsed| &parsed.value else return null;
        for (state.subagent_sessions) |ws| {
            if (std.mem.eql(u8, ws.session, id)) return ws;
        }
        return null;
    }

    fn apply_subagent_session_settings(
        runner: *Runner,
        subagent: ymir_app.subagent_tabs.Subagent,
        ws: gui.headless_fixture.SubagentSession,
    ) void {
        if (ws.title.len > 0) runner.app.subagents.set_name(subagent, ws.title);
        runner.app.subagents.set_display(subagent, .null);
        for (ws.settings) |setting| {
            if (std.mem.eql(u8, setting.key, "x-ymir/state")) {
                runner.app.subagents.set_display(subagent, setting.value);
                break;
            }
        }
    }

    fn populate_background_rosters(
        runner: *Runner,
        arena: Allocator,
        summaries: []const wire.SessionSummary,
    ) !void {
        const state = if (runner.host_state) |*parsed| &parsed.value else return;
        if (state.subagents_list.len == 0) return;
        const rosters = &runner.app.side.background;
        rosters.clear();
        for (summaries) |summary| {
            for (state.subagents_list) |entry| {
                if (!std.mem.eql(u8, entry.session, summary.id)) continue;
                const copy = try arena.alloc(wire.SubagentInfo, entry.subagents.len);
                for (entry.subagents, copy) |w, *dst| {
                    dst.* = runner.apply_subagent_overrides(w);
                }
                rosters.append(summary.id, copy, &.{}) catch |err| switch (err) {
                    error.InvalidSubagent, error.TooManySubagents => break,
                    error.OutOfMemory => return error.OutOfMemory,
                };
                for (copy) |w| {
                    const ws = runner.find_subagent_session(w.session) orelse continue;
                    if (ws.title.len > 0) rosters.set_need_you_name(w.session, ws.title);
                    for (ws.settings) |setting| {
                        if (std.mem.eql(u8, setting.key, "x-ymir/state")) {
                            rosters.set_need_you_display(w.session, setting.value);
                            break;
                        }
                    }
                }
                break;
            }
        }
    }

    fn load_session_subagents(runner: *Runner, arena: Allocator, session_id: []const u8) !void {
        const state = if (runner.host_state) |*parsed| &parsed.value else return;
        const owner = runner.app.btw.parent_of(session_id);
        for (state.subagents_list) |entry| {
            if (!std.mem.eql(u8, entry.session, owner)) continue;
            const copy = try arena.alloc(wire.SubagentInfo, entry.subagents.len);
            for (entry.subagents, copy) |w, *dst| {
                dst.* = runner.apply_subagent_overrides(w);
            }
            if (runner.app.load_subagents(copy)) {
                runner.app.composer.set_notice(.info, "Subagent list is partial", .{});
            }
            for (copy) |w| {
                if (runner.app.subagents.find(w.session)) |subagent| {
                    if (runner.find_subagent_session(w.session)) |ws| {
                        runner.apply_subagent_session_settings(subagent, ws);
                    }
                    for (runner.subagent_models.items) |ov| {
                        if (std.mem.eql(u8, ov.session, w.session)) {
                            const meta = &runner.app.subagents.meta[@backingInt(subagent)];
                            if (ov.thinking) |t| meta.thinking.set(t);
                        }
                    }
                } else if (runner.find_subagent_session(w.session)) |ws| {
                    if (ws.title.len > 0) {
                        runner.app.subagents.set_need_you_name(w.session, ws.title);
                    }
                    for (ws.settings) |setting| {
                        if (std.mem.eql(u8, setting.key, "x-ymir/state")) {
                            runner.app.subagents.set_need_you_display(w.session, setting.value);
                            break;
                        }
                    }
                }
            }
            return;
        }
    }

    fn apply_scripted_plan(runner: *Runner, arena: Allocator) !void {
        const result: wire.PlanReadResult = if (runner.host_state) |*parsed|
            parsed.value.plan_read
        else
            .{};
        runner.app.toasts.live_ms = runner.screen.now_ms();
        const outcome = try runner.app.plan.apply_wire(
            runner.gpa,
            arena,
            runner.project_root,
            runner.app.current(),
            result,
        );
        runner.app.apply_plan_outcome(outcome) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyRows, error.TextTooLarge, error.BadData => {},
        };
    }

    fn load_scripted_subagent(runner: *Runner, arena: Allocator) !void {
        const app = runner.app;
        const tab = app.active_subagent_tab() orelse return;
        const subagent = app.subagents.opened[tab];
        const id = try arena.dupe(u8, app.subagent_tab_id(tab));
        if (app.subagent_loaded()) |shown| {
            if (std.mem.eql(u8, shown, id) and app.subagent_load.state == .ready) return;
        }
        app.subagent_load = .{};
        app.subagent_timeline.clear();
        app.subagent_view.reset();
        const ws = runner.find_subagent_session(id) orelse {
            app.set_subagent_load(id, .missing);
            return;
        };
        runner.apply_subagent_session_settings(subagent, ws);
        if (ws.missing) {
            app.set_subagent_load(id, .missing);
            return;
        }
        const snapshot: wire.Snapshot = .{
            .snapshot_seq = 0,
            .session = .{ .id = id, .title = ws.title, .status = .idle, .last_seq = 0 },
        };
        try app.subagent_timeline.load(arena, snapshot);
        for (ws.lines) |line| {
            if (line.len == 0) continue;
            const message = try runner.decode_line(line) orelse continue;
            const event = switch (message) {
                .event => |ev| ev,
                .request, .host_closing, .unknown => continue,
            };
            _ = try app.subagent_timeline.apply(arena, event);
        }
        app.subagent_view.reset();
        app.set_subagent_load(id, .ready);
        if (app.diff.pick.recorded()) app.diff_pending = true;
        const named = (app.subagents.identities[@backingInt(subagent)].name_len orelse 0) > 0;
        if (!named and ws.title.len > 0) app.subagents.set_name(subagent, ws.title);
    }

    fn load_scripted_recorded_diff(runner: *Runner, arena: Allocator) !void {
        const app = runner.app;
        const changes = ymir_client.diff;
        var turn_buffer: [changes.TURNS_MAX]changes.TurnRef = undefined;
        const turn: ?[]const u8 = switch (app.diff.pick) {
            .changes, .uncommitted, .all => "",
            .last, .turn => turn: {
                for (changes.changed_turns(app.diff_timeline(), &turn_buffer)) |candidate| {
                    if (app.diff.pick == .last or candidate.number == app.diff.turn) {
                        break :turn candidate.id;
                    }
                }
                break :turn null;
            },
        };
        const recorded: changes.DiffFiles = if (turn) |id| try changes.recorded_turn_files(
            arena,
            app.diff_timeline(),
            app.project_root(),
            ymir_app.diff_view.FILES_MAX,
            id,
        ) else .{ .files = &.{} };
        try app.diff.load_ordered(recorded.files, "", "");
        app.diff.truncated = recorded.truncated;
        app.diff.source = .recorded;
        app.put_diff_keep();
        app.use_recorded_source();
    }

    fn load_scripted_diff(runner: *Runner, arena: Allocator) !void {
        const app = runner.app;
        if (app.diff.pick.recorded()) return runner.load_scripted_recorded_diff(arena);
        if (runner.diff_fail) |message| {
            runner.diff_fail = null;
            return app.diff.ask_failed(runner.text(message));
        }
        if (app.active_subagent_tab()) |tab| {
            const subagent_id = app.subagent_tab_id(tab);
            if (runner.host_state) |*parsed| {
                for (parsed.value.subagent_diffs) |entry| {
                    if (!std.mem.eql(u8, entry.subagent, subagent_id)) continue;
                    const files = try ymir_client.diff.files_from_result(
                        arena,
                        entry.result,
                        ymir_app.diff_view.FILES_MAX,
                    );
                    app.diff.truncated = entry.result.truncated or files.truncated;
                    app.diff.subagent.set(
                        true,
                        entry.result.worktree orelse "",
                        entry.result.base orelse "",
                        entry.result.shared,
                        entry.result.removed,
                    );
                    app.take_diff(files.files);
                    app.diff.probe_source = false;
                    app.put_diff_keep();
                    return;
                }
            }
            // Fall back to recorded transcript diff when the subagent has no git worktree diff.
            return runner.load_scripted_recorded_diff(arena);
        }
        if (runner.project_patch) |bytes| {
            const limit = ymir_app.diff_view.FILES_MAX;
            const files = try ymir_client.diff.files(arena, bytes, limit);
            app.diff.truncated = files.truncated;
            app.diff.subagent.clear();
            app.take_diff(files.files);
            app.diff.probe_source = false;
            app.put_diff_keep();
        } else if (runner.has_subagent_diffs()) {
            app.diff.subagent.clear();
            app.take_diff(&.{});
            app.diff.probe_source = false;
            app.put_diff_keep();
        }
    }

    fn perform_scripted_cleanup(runner: *Runner, arena: Allocator) !void {
        const app = runner.app;
        const req = app.cleanup_pending orelse app.cleanup.take_request() orelse return;
        app.cleanup_pending = null;
        const state = if (runner.host_state) |*parsed| &parsed.value else {
            switch (req.action) {
                .plan => app.cleanup.apply_plan(req.generation, &.{}, &.{}, "Unavailable"),
                .keep, .retry, .discard => {
                    app.cleanup.apply_result(req.generation, &.{}, "Unavailable");
                },
            }
            return;
        };
        switch (req.action) {
            .plan => {
                var items: std.ArrayList(ymir_app.CleanupDialog.DiscardTree) = .empty;
                for (state.cleanup_plan) |entry| {
                    if (string_listed(runner.resolved_cleanup.items, entry.run_id)) continue;
                    if (req.count > 0) {
                        var wanted = false;
                        for (0..req.count) |i| {
                            if (std.mem.eql(u8, req.id_at(@intCast(i)), entry.run_id)) {
                                wanted = true;
                                break;
                            }
                        }
                        if (!wanted) continue;
                    }
                    try items.append(arena, .{
                        .path = entry.path,
                        .branch = entry.branch,
                    });
                }
                app.cleanup.apply_plan(req.generation, items.items, &.{}, "");
            },
            .keep, .retry, .discard => {
                var ended: std.ArrayList([]const u8) = .empty;
                for (0..req.count) |i| {
                    const id = req.id_at(@intCast(i));
                    try append_unique_id(runner.gpa, &runner.resolved_cleanup, id);
                    try ended.append(arena, try arena.dupe(u8, id));
                    if (app.subagents.find(id)) |subagent| {
                        const idx = @backingInt(subagent);
                        app.subagents.meta[idx].needs_you = false;
                        app.subagents.meta[idx].cleanup = .none;
                    }
                }
                app.cleanup.apply_result(req.generation, ended.items, "");
                if (app.current()) |cur| try runner.load_session_subagents(arena, cur);
            },
        }
    }

    fn perform_scripted_subagent_resume(runner: *Runner, arena: Allocator) !void {
        const app = runner.app;
        const pending = app.pending_resume orelse return;
        app.pending_resume = null;
        const run_id = try arena.dupe(u8, pending.get());
        const now = runner.screen.now_ms();
        const until = now +| toasts.ERROR_MS;
        if (runner.host_state) |*parsed| {
            if (parsed.value.resume_error.len > 0) {
                const why = try arena.print("Resume: {s}", .{parsed.value.resume_error});
                app.toasts.push(.failure, why, until);
                return;
            }
        }
        remove_id(runner.gpa, &runner.paused_subagents, run_id);
        try append_unique_id(runner.gpa, &runner.resumed_subagents, run_id);
        if (app.subagents.find(run_id)) |subagent| {
            const idx = @backingInt(subagent);
            app.subagents.states[idx] = .running;
            app.subagents.meta[idx].paused = false;
        }
        app.toasts.push(.info, try arena.print("Resume: {s}", .{run_id}), until);
    }

    fn perform_scripted_set_subagent_model(
        runner: *Runner,
        arena: Allocator,
        pick: @FieldType(ymir_app.app.Intent, "set_subagent_model"),
    ) !void {
        const app = runner.app;
        const run_id = try arena.dupe(u8, pick.subagent.get());
        var model: ?[]const u8 = null;
        var thinking: ?[]const u8 = null;
        const sent = switch (pick.chosen) {
            .model, .typed => blk: {
                const write = app.palette.write_of(pick.chosen) orelse return;
                if (write.value != .string) return;
                model = try arena.dupe(u8, write.value.string);
                break :blk model.?;
            },
            .thinking => |level| blk: {
                thinking = @tagName(level);
                break :blk thinking.?;
            },
            else => return,
        };
        const now = runner.screen.now_ms();
        var text_buffer: [toasts.TEXT_BYTES_MAX]u8 = undefined;
        if (runner.host_state) |*parsed| {
            if (parsed.value.set_model_error.len > 0) {
                const msg = std.mem.print(
                    &text_buffer,
                    "Change model…: {s}",
                    .{parsed.value.set_model_error},
                ) catch parsed.value.set_model_error;
                app.toasts.push_error(msg, now);
                return;
            }
        }
        var updated = false;
        for (runner.subagent_models.items) |*entry| {
            if (!std.mem.eql(u8, entry.session, run_id)) continue;
            if (model) |m| {
                if (entry.model) |old| runner.gpa.free(old);
                entry.model = try runner.gpa.dupe(u8, m);
            }
            if (thinking) |t| {
                if (entry.thinking) |old| runner.gpa.free(old);
                entry.thinking = try runner.gpa.dupe(u8, t);
            }
            updated = true;
            break;
        }
        if (!updated) {
            const session_copy = try runner.gpa.dupe(u8, run_id);
            errdefer runner.gpa.free(session_copy);
            const model_copy = if (model) |m| try runner.gpa.dupe(u8, m) else null;
            errdefer if (model_copy) |m| runner.gpa.free(m);
            const thinking_copy = if (thinking) |t| try runner.gpa.dupe(u8, t) else null;
            try runner.subagent_models.append(runner.gpa, .{
                .session = session_copy,
                .model = model_copy,
                .thinking = thinking_copy,
            });
        }
        if (app.subagents.find(run_id)) |subagent| {
            const idx = @backingInt(subagent);
            if (model) |m| app.subagents.meta[idx].model.set(m);
            if (thinking) |t| app.subagents.meta[idx].thinking.set(t);
        }
        const msg = std.mem.print(&text_buffer, "{s} → {s}", .{ run_id, sent }) catch sent;
        app.toasts.push(.info, msg, now +| toasts.ERROR_MS);
    }

    /// The scripted host's `vcs/diff` reply of each picked subagent, counted as `link.zig`
    /// `poll_subagent_diffs` counts a live one; a subagent with no reply reads as failed.
    fn poll_scripted_subagent_diffs(runner: *Runner, arena: Allocator) !void {
        const app = runner.app;
        const SubagentDiff = @FieldType(App, "subagent_diff");
        const roster = app.subagents.count;
        if (roster == 0) return;
        const wall_ms = app.wall_ms;
        var candidates: [SubagentDiff.ENTRIES_MAX]SubagentDiff.Candidate = undefined;
        for (candidates[0..roster], 0..) |*candidate, index| {
            const i: u32 = @intCast(index);
            const id = app.subagents.session_id(i);
            candidate.* = .of(id, app.subagents.states[i], &app.subagents.meta[i], wall_ms);
        }
        var picks: [SubagentDiff.READS_MAX]u32 = undefined;
        for (app.subagent_diff.begin(candidates[0..roster], wall_ms, &picks)) |index| {
            const candidate = candidates[index];
            const read: SubagentDiff.Read = read: {
                const parsed = runner.host_state orelse break :read .failed;
                for (parsed.value.subagent_diffs) |entry| {
                    if (!std.mem.eql(u8, entry.subagent, candidate.id)) continue;
                    if (entry.result.removed) break :read .gone;
                    break :read .{ .counts = try SubagentDiff.count_result(arena, entry.result) };
                }
                break :read .failed;
            };
            app.subagent_diff.finish(candidate, wall_ms, read);
        }
    }

    const ProjectPatchError = std.Io.Dir.OpenError || std.Io.Dir.StatFileError ||
        std.Io.File.ReadPositionalError || Allocator.Error || error{BadPatch};

    fn load_project_patch(
        runner: *Runner,
        fixture_path: []const u8,
    ) ProjectPatchError!?[]const u8 {
        const io = runner.io;
        const parent = std.fs.path.dirname(fixture_path) orelse ".";
        const dir = try std.Io.Dir.cwd().openDir(io, parent, .{});
        defer dir.close(io);
        const name = "changes.patch";
        const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err|
            switch (err) {
                error.FileNotFound => return null,
                else => |rest| return rest,
            };
        if (stat.kind != .file) return error.BadPatch;
        const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
        defer file.close(io);
        const opened = try file.stat(io);
        if (opened.kind != .file or opened.size > wire.MESSAGE_BYTES_MAX) return error.BadPatch;
        const bytes = try runner.gpa.alloc(u8, @intCast(opened.size));
        errdefer runner.gpa.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.BadPatch;
        return bytes;
    }

    /// `--backends FILE`: the launch session's agent backends (`Backends`).
    fn load_backends(runner: *Runner, path: []const u8) !void {
        const limit: std.Io.Limit = .limited(BACKENDS_BYTES_MAX);
        const read = std.Io.Dir.cwd().readFileAlloc(runner.io, path, runner.gpa, limit);
        const bytes = read catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return runner.fail(try runner.scratch().print(
                "backends {s}: {t}",
                .{ path, err },
            )),
        };
        defer runner.gpa.free(bytes);
        const options: std.json.ParseOptions = .{ .allocate = .alloc_always };
        const parsed = std.json.parseFromSlice(Backends, runner.gpa, bytes, options);
        runner.backends = parsed catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return runner.fail(try runner.scratch().print(
                "backends {s}: {t}",
                .{ path, err },
            )),
        };
    }

    /// The backends of the open session: `--backends` when it is the launch session.
    fn launch_backends(runner: *const Runner) ?*const Backends {
        if (runner.backends == null) return null;
        const launch = runner.launch orelse return null;
        const open = runner.scripted_current() orelse return null;
        if (open != launch) return null;
        return &runner.backends.?.value;
    }

    /// A session pick of a model that the cold launch session lists for the Claude subscription
    /// moves the session to the native agent, as the host's settings/write does.
    fn moves(runner: *const Runner, scope: wire.WriteScope, value: []const u8) bool {
        if (runner.backend != .claude_code_cold) return false;
        if (scope != .session) return false;
        const backends = runner.launch_backends() orelse return false;
        const provider, const id = std.mem.cutScalar(u8, value, '/') orelse return false;
        for (backends.subscription) |model| {
            if (!std.mem.eql(u8, model.provider, provider)) continue;
            if (std.mem.eql(u8, model.id, id)) return true;
        }
        return false;
    }

    /// The launch session moves to the native agent, which reports the model it opens with.
    fn move_native(runner: *Runner) !void {
        const backends = runner.launch_backends().?;
        runner.backend = .native;
        const model = backends.native_model;
        const name = try runner.scratch().print("{s}/{s}", .{ model.provider, model.id });
        try runner.setting_update(runner.launch.?, .session, "model", name);
    }

    fn start_usage(runner: *Runner, unix_ms: i64, methods: []const u8) !void {
        if (runner.real != null) return runner.fail("usage-host requires a scripted host");
        if (runner.app.current() == null) try runner.new_session();
        if (runner.usage_host) |*previous| previous.deinit(runner.io);
        runner.usage_host = null;
        const io = runner.io;
        var listener = try std.Io.net.IpAddress.listen(&.{ .ip4 = .loopback(0) }, io, .{});
        defer listener.deinit(io);
        var client = try Client.init(runner.gpa, io, .{ .timeout_ms = 500 });
        errdefer client.deinit();
        // The listener is already bound on loopback and its queue is empty.
        const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
        client.adopt(.{ .socket = stream }) catch |err| {
            stream.close(io);
            return err;
        };
        const peer = try listener.accept(io);
        errdefer peer.close(io);
        var writer = peer.writer(io, &.{});
        try writer.interface.print(
            "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"protocol_version\":1," ++
                "\"server_info\":{{\"name\":\"script\",\"version\":\"1\"}}," ++
                "\"client\":{{\"id\":\"script\",\"level\":\"drive\"}}," ++
                "\"capabilities\":{{\"methods\":{s}}}}}}}\n",
            .{methods},
        );
        try writer.interface.flush();
        _ = try client.handshake(runner.scratch());
        runner.app.status.usage.connected(client.serves(usage_wire.METHOD));
        runner.usage_host = .{
            .clock = .{ .elapsed_ms = 0, .unix_ms = unix_ms },
            .client = client,
            .peer = peer,
        };
    }

    fn reply_usage(runner: *Runner, relative: []const u8) !void {
        if (runner.usage_host == null) return runner.fail("usage-reply requires a scripted host");
        const host = &runner.usage_host.?;
        const before = host.client.provider_usage.id orelse
            return runner.fail("usage-reply has no pending request");
        const folder = std.fs.path.dirname(runner.options.script) orelse ".";
        const path = try std.fs.path.resolve(runner.scratch(), &.{ folder, relative });
        const data = try std.Io.Dir.cwd().readFileAlloc(
            runner.io,
            path,
            runner.scratch(),
            .limited(usage_wire.REPLY_BYTES_MAX),
        );
        // The fixture is pretty-printed JSON. Put exactly one reply on the wire.
        const line = try runner.scratch().alloc(u8, data.len + 1);
        var used: u32 = 0;
        for (data) |byte| {
            if (byte == '\n' or byte == '\r') continue;
            line[used] = byte;
            used += 1;
        }
        line[used] = '\n';
        var writer = host.peer.writer(runner.io, &.{});
        try writer.interface.writeAll(line[0 .. used + 1]);
        try writer.interface.flush();
        for (0..headless.SETTLE_MS / SETTLE_POLL_MS + 1) |_| {
            try runner.settle();
            if (host.client.provider_usage.id != before) return;
            try runner.sleep(SETTLE_POLL_MS);
        }
        return runner.fail("usage-reply did not match the pending request");
    }

    fn open_profile(runner: *Runner, relative: []const u8) !void {
        const folder = std.fs.path.dirname(runner.options.script) orelse ".";
        const path = try std.fs.path.resolve(runner.scratch(), &.{ folder, relative });
        var arena: std.heap.ArenaAllocator = .init(runner.app.gpa);
        const result = read_profile(arena.allocator(), runner.io, path) catch |err| {
            arena.deinit();
            return err;
        };
        const view = &runner.app.profiler;
        view.open_modal("profile-reply");
        _ = view.take_fetch();
        try view.set_profile(arena, result, runner.app.wall_ms);
        try runner.settle();
    }

    fn read_profile(
        arena: Allocator,
        io: std.Io,
        path: []const u8,
    ) !ymir_client.wire.XSessionProfileResult {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
        return std.json.parseFromSliceLeaky(
            ymir_client.wire.XSessionProfileResult,
            arena,
            bytes,
            .{},
        );
    }

    fn expect_usage_meter(runner: *Runner, used: u8, tick: u8) !void {
        const id = runner.ctx.find_tag("usage_meter") orelse
            return runner.fail("no usage meter");
        const box = runner.ctx.box_of(id) orelse return runner.fail("no usage meter box");
        var image = try runner.screen.inner.capture(runner.gpa);
        defer image.deinit(runner.gpa);
        const d = runner.density;
        const x0: u32 = @intFromFloat(@round(@max(0, box.x * d)));
        const y: u32 = @intFromFloat(@round(@max(0, box.center().y * d)));
        const width: u32 = @intFromFloat(@round(box.width * d));
        if (y >= image.height or width == 0 or x0 + width > image.width)
            return runner.fail("usage meter is outside the image");
        const red = rgb_of(runner.ctx.rgba_of(.danger));
        const pace = rgb_of(runner.ctx.rgba_of(.strong));
        var right: ?u32 = null;
        var marker: ?u32 = null;
        for (0..width) |index| {
            const x: u32 = @intCast(index);
            const rgb = image.pixel(x0 + x, y)[0..3];
            if (std.mem.eql(u8, rgb, &red)) right = x + 1;
            if (std.mem.eql(u8, rgb, &pace)) marker = x;
        }
        const used_x = right orelse return runner.fail("no red fill in the usage meter");
        const tick_x = marker orelse return runner.fail("no pace tick in the usage meter");
        // Allow raster rounding at the rounded fill edge and the one-device-pixel tick.
        if (@abs(@as(i64, used_x) * 100 - @as(i64, width) * used) > 200 or
            @abs(@as(i64, tick_x) * 100 - @as(i64, width) * tick) > 200)
            return runner.fail("usage fill or pace tick has the wrong position");
    }

    fn rgb_of(color: ymui.layout_types.Color) [3]u8 {
        return .{ @intFromFloat(color.r), @intFromFloat(color.g), @intFromFloat(color.b) };
    }
    const HoverDriver = struct {
        runner: *Runner,

        pub fn move_and_settle(d: *@This(), position: Point) !void {
            try d.runner.push(.{ .motion = .{
                .position = position,
                .mods = modifiers_of(d.runner.held),
            } });
            try d.runner.settle();
        }
    };

    fn format_audit_failure(
        runner: *Runner,
        verb: []const u8,
        report: *const qa_audit.AuditReport,
    ) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(runner.scratch());
        const w = &out.writer;
        try w.print("{s}: {d} violation(s) (interactive={d}, hover_swept={d}):", .{
            verb,
            report.total_violations,
            report.interactive_count,
            report.hover_targets_swept,
        });
        for (report.slice()) |*v| {
            try w.writeAll("\n  - ");
            try v.write(w);
        }
        return out.written();
    }

    /// Keeps what the script's commands read from `frame`: its slices end with the next one.
    fn read_frame(runner: *Runner, frame: *const ymui.Frame) !void {
        runner.nodes = .empty;
        runner.lint = null;
        _ = runner.frame_arena.reset(.retain_capacity);
        const arena = runner.frame_arena.allocator();
        if (runner.script.roles) {
            runner.nodes = query.FrameSnapshot.capture(arena, frame, runner.ctx) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return runner.fail(@errorName(err)),
                };
        }
        if (runner.linting) runner.lint = try layout_lint.check(arena, frame, runner.ctx, .{
            .measure = .of(runner.screen),
        });
    }

    /// Prints each layout fault of the settled frame; the result is their number.
    fn lint_frame(runner: *Runner) !u32 {
        try runner.settle();
        runner.linting = true;
        defer runner.linting = false;
        _ = try runner.step();
        const report = runner.lint orelse return runner.fail("no frame");
        if (report.controls == 0 or report.texts == 0) return runner.fail("an empty frame");
        for (report.faults) |fault| {
            try runner.out.print("fault {d:.0}x{d:.0} {f}\n", .{
                runner.width,
                runner.height,
                fault,
            });
        }
        const summary = "layout {d:.0}x{d:.0}: {d} controls, {d} texts, {d} faults, {d} allowed\n";
        try runner.out.print(summary, .{
            runner.width,
            runner.height,
            report.controls,
            report.texts,
            report.faults.len,
            report.allowed,
        });
        return @intCast(report.faults.len);
    }

    fn expect_layout_sizes(runner: *Runner) !void {
        const width = runner.width;
        const height = runner.height;
        var faults: u32 = 0;
        for (layout_lint.SWEEP_SIZES) |size| {
            try runner.resize(size.width, size.height, runner.density);
            faults += try runner.lint_frame();
        }
        try runner.resize(width, height, runner.density);
        if (faults > 0) return runner.fail("layout faults");
    }

    fn focused_name(runner: *const Runner) []const u8 {
        const node = runner.nodes.find_first(.{ .focused = true }) orelse return "no element";
        return if (node.name.len > 0) node.name else node.id_path;
    }

    fn press_tab(runner: *Runner, shift: bool) !ymui.Id {
        const mods: ymui.event.Modifiers = .{ .shift = shift };
        for ([_]ymui.sim.KeyTransition{ .press, .release }) |transition| {
            try runner.emit(.{ .key = .{ .code = .tab, .mods = mods, .transition = transition } });
        }
        try runner.settle();
        return runner.ctx.focus;
    }

    fn expect_tab_walk(runner: *Runner, stops_min: u32) !void {
        var buffer: [TAB_STOPS_MAX]ymui.Id = undefined;
        var stops: std.ArrayList(ymui.Id) = .initBuffer(&buffer);
        while (true) {
            const at = try runner.press_tab(false);
            if (at == .none) return runner.fail("Tab leaves no focus");
            if (std.mem.findScalar(ymui.Id, stops.items, at)) |index| {
                if (index == 0) break;
                return runner.fail(try runner.scratch().print("Tab goes back to stop {d}, {s}", .{
                    index + 1,
                    runner.focused_name(),
                }));
            }
            if (stops.items.len == TAB_STOPS_MAX) return runner.fail("too many Tab stops");
            stops.appendAssumeCapacity(at);
            try runner.out.print("tab {d} {s}\n", .{ stops.items.len, runner.focused_name() });
        }
        var left = stops.items.len;
        while (left > 0) {
            left -= 1;
            if (try runner.press_tab(true) == stops.items[left]) continue;
            const name = runner.focused_name();
            const reason = "Shift+Tab goes to {s}, not to stop {d}";
            return runner.fail(try runner.scratch().print(reason, .{ name, left + 1 }));
        }
        if (stops.items.len < stops_min) return runner.fail(try runner.scratch().print(
            "{d} Tab stops, want {d}",
            .{ stops.items.len, stops_min },
        ));
    }

    fn dump_roles(runner: *Runner, filter: []const u8) !void {
        for (0..runner.nodes.nodes.len) |index| {
            const node = runner.nodes.view(@fromBackingInt(@as(u32, @intCast(index))));
            if (node.role == .none or !node.visible) continue;
            if (filter.len > 0 and std.mem.find(u8, node.name, filter) == null and
                std.mem.find(u8, @tagName(node.role), filter) == null) continue;
            try runner.out.print("{d:.0} {d:.0} {d:.0} {d:.0} @{t}:{s}{s} value={f} tag={s}\n", .{
                node.rect.x,
                node.rect.y,
                node.rect.width,
                node.rect.height,
                node.role,
                node.name,
                if (node.focused) " focused" else "",
                std.json.fmt(node.value, .{}),
                node.tag,
            });
        }
    }

    fn audit_frame(runner: *Runner) !void {
        const report = try qa_audit.audit_frame(
            runner.gpa,
            runner.ctx,
            runner.screen.metrics(),
            .{},
        );
        if (!report.ok()) {
            return runner.fail(try runner.format_audit_failure("audit-frame", &report));
        }
    }

    fn audit_hover_sweep(runner: *Runner, max_targets: u32) !void {
        var driver: HoverDriver = .{ .runner = runner };
        const report = try qa_audit.audit_hover_sweep(
            runner.gpa,
            runner.ctx,
            runner.screen.metrics(),
            &driver,
            .{ .max_hover_targets = max_targets },
        );
        if (!report.ok()) {
            return runner.fail(try runner.format_audit_failure("audit-hover-sweep", &report));
        }
    }

    fn audit_matrix(runner: *Runner, max_targets: u32) !void {
        const saved_w = runner.width;
        const saved_h = runner.height;
        const saved_d = runner.density;
        const matrix_sizes = [_][2]f32{
            .{ 800, 600 },
            .{ 1024, 768 },
            .{ 1280, 800 },
            .{ 1440, 900 },
        };
        const matrix_densities = [_]f32{ 1, 2 };
        var driver: HoverDriver = .{ .runner = runner };

        for (matrix_sizes) |sz| {
            for (matrix_densities) |dens| {
                try runner.resize(sz[0], sz[1], dens);
                const frame_rep = try qa_audit.audit_frame(
                    runner.gpa,
                    runner.ctx,
                    runner.screen.metrics(),
                    .{},
                );
                if (!frame_rep.ok()) {
                    const msg = try runner.scratch().print("audit-matrix {d:.0}x{d:.0}@{d:.0}x", .{
                        sz[0],
                        sz[1],
                        dens,
                    });
                    return runner.fail(try runner.format_audit_failure(msg, &frame_rep));
                }
                const hover_rep = try qa_audit.audit_hover_sweep(
                    runner.gpa,
                    runner.ctx,
                    runner.screen.metrics(),
                    &driver,
                    .{ .max_hover_targets = max_targets },
                );
                if (!hover_rep.ok()) {
                    const msg = try runner.scratch().print(
                        "audit-matrix hover {d:.0}x{d:.0}@{d:.0}x",
                        .{ sz[0], sz[1], dens },
                    );
                    return runner.fail(try runner.format_audit_failure(msg, &hover_rep));
                }
            }
        }
        try runner.resize(saved_w, saved_h, saved_d);
    }

    // Frames.

    /// One frame, then what it asked. True: the app wants another frame.
    fn step(runner: *Runner) !bool {
        defer _ = runner.arena_state.reset(.retain_capacity);
        var host_changed = false;
        if (runner.real) |real| {
            const arena = runner.arena_state.allocator();
            runner.app.toasts.live_ms = runner.screen.now_ms();
            // A real host's subagents end in wall time; the scripted host keeps 0.
            runner.app.wall_ms = std.Io.Timestamp.now(runner.io, .real).toMilliseconds();
            host_changed = real.pump(runner.app, arena, runner.now_ms());
        } else if (runner.usage_host) |*host| {
            _ = try host.client.poll_message(runner.scratch());
            host_changed = try runner.app.status.usage.update(
                &host.client,
                runner.app.current(),
                host.clock,
            );
        }
        // Paste reads the script's clipboard, as the window reads the system's.
        runner.ctx.clipboard = .{ .memory = runner.screen.clipboard.items };
        const ui_res = runner.screen.inner.fonts.set_family(
            false,
            runner.app.fonts.family(.ui),
        );
        const code_res = runner.screen.inner.fonts.set_family(
            true,
            runner.app.fonts.family(.code),
        );
        if (runner.screen.inner.fonts.native != null) {
            runner.app.fonts.set_found(.ui, ui_res.found);
            runner.app.fonts.set_found(.code, code_res.found);
        }
        if (ui_res.changed or code_res.changed) runner.screen.inner.atlas.reset();
        runner.screen.inner.fonts.set_interface_size(runner.app.ui_font);
        runner.screen.inner.fonts.set_code_size(runner.app.code_font);
        const session_path = @import("session_path.zig");
        if (runner.real != null) {
            session_path.find(runner.app, runner.io, .{ .project = runner.project_root });
        } else if (runner.options.fixture) |path| {
            session_path.find(runner.app, runner.io, .{ .fixture = path });
        }
        const frame = ymui.renderer.run_frame(
            runner.ctx,
            runner.screen,
            runner.app,
        ) catch |err| {
            if (err != error.LayoutFailed) return err;
            const grew = if (runner.err_out) |out|
                runner.ctx.recover_layout_error(runner.gpa, out)
            else blk: {
                var buf: [1024]u8 = undefined;
                var stderr = std.Io.File.stderr().writer(runner.io, &buf);
                break :blk runner.ctx.recover_layout_error(runner.gpa, &stderr.interface);
            };
            runner.screen.input.clear_frame();
            return grew or host_changed;
        };
        if (runner.script.roles or runner.linting) try runner.read_frame(&frame);
        try runner.check_places();
        if (runner.app.take_alert() != null) runner.alerts += 1;
        if (@import("skill_install.zig").perform(
            runner.app,
            runner.io,
            runner.options.environ_map.get("HOME"),
        )) runner.ctx.refresh(@src());
        if (runner.app.status.usage.take_web_url()) |url| {
            try runner.out.print("{s}\n", .{url});
        }
        // As the window does after drawing: save the rich block the frame asked for, and log
        // the toast text, which names the file.
        const export_request = runner.app.view.take_rich_export();
        if (export_request) |request| {
            var path: [toasts.PATH_BYTES_MAX]u8 = undefined;
            const shown = rich_export.export_block(
                &runner.screen.inner,
                runner.ctx,
                runner.app,
                &frame,
                request,
                .{
                    .project_folder = runner.project_root,
                    .now_ms = runner.screen.now_ms(),
                    .path = &path,
                },
            );
            try runner.out.print("export: {s}\n", .{shown orelse "no open session"});
        }
        const preview_opened = @import("composer_image.zig").open(runner.app, &runner.screen.inner);
        // A scripted step waits for the image jobs: its next frame shows the images.
        const images_pumped = runner.image_jobs.pump(runner.app, &runner.screen.inner);
        const images_settled = try runner.image_jobs.settle(
            runner.app,
            &runner.screen.inner,
            JOB_TIMEOUT_MS,
        );
        const image_opened = preview_opened or images_pumped or images_settled;
        const composer = &runner.app.composer;
        const mic_clicked = composer.mic_clicked;
        composer.mic_clicked = false;
        if (!runner.app.client_settings.mic_enabled) {
            composer.voice = .off;
        } else if (composer.voice == .off) {
            composer.voice = .idle;
        } else if (mic_clicked) {
            if (runner.mic_result) |words| {
                if (composer.voice == .recording) {
                    _ = try composer.insert_at_caret(
                        runner.gpa,
                        runner.text(words),
                        runner.screen.now_ms(),
                    );
                    composer.voice = .idle;
                } else composer.voice = .recording;
            } else runner.app.toasts.push_error(
                "No headless microphone fixture.",
                runner.screen.now_ms(),
            );
        }
        if (runner.app.composer.pick_files) runner.app.composer.pick_files = false;
        if (runner.app.files.take_reveal()) |relative| {
            const path = @import("file_reveal.zig").reveal_path(
                runner.io,
                runner.arena_state.allocator(),
                runner.project_root,
                relative,
            ) catch |err| blocked: {
                log.warn("Cannot reveal project file: {t}", .{err});
                break :blocked null;
            };
            if (path) |file| try runner.out.print("reveal {s}\n", .{file});
        }
        const Persistence = @import("state_store").Persistence;
        var storage_dropped = false;
        if (runner.app.storage_page.take_drop()) {
            if (runner.state_dir) |dir| {
                const now = std.Io.Timestamp.now(runner.io, .real);
                try Persistence.drop_pastes(runner.io, runner.arena_state.allocator(), dir, now);
            }
            runner.app.storage_page.state = .requested;
            storage_dropped = true;
        }
        _ = runner.app.storage_page.take_show();
        const storage_started = StorageJob.pump(
            &runner.storage_job,
            runner.io,
            runner.app,
            runner.state_dir,
            runner.screen.inner.wake_type,
        );
        // A scripted step waits for the walk: its next frame shows the sizes.
        const storage_settled = try StorageJob.settle(
            &runner.storage_job,
            runner.io,
            runner.app,
            JOB_TIMEOUT_MS,
        );
        const storage_changed = storage_started or storage_settled or storage_dropped;
        // Browser requests are never dispatched by the offscreen runner.
        _ = runner.app.pulls.take_url();
        var work: ymir_app.github.Work = undefined;
        const github_changed = runner.app.pulls.take(&work);
        if (github_changed) {
            const answer = runner.github.execute(runner.gpa, runner.io, &work);
            runner.app.pulls.receive(answer, runner.screen.now_ms());
        }
        const terminal_changed = try runner.terminals.pump(
            &runner.app.terminals,
            runner.gpa,
            runner.io,
            runner.arena_state.allocator(),
            .{
                .folder = runner.project_root,
                .environ = runner.options.environ_map,
                .mode = .headless,
            },
        );
        const local_due = if (runner.real == null) blk: {
            const q = runner.app.local_queue() orelse break :blk false;
            break :blk q.due and q.count > 0 and !runner.app.turn_running() and
                !runner.app.command_running() and runner.app.composer.editing == .none;
        } else false;
        const plan_exported = runner.app.perform_plan_export(
            runner.io,
            runner.options.environ_map.get("HOME"),
            runner.project_root,
            false,
        );
        const busy = mic_clicked or host_changed or frame.refresh != null or
            runner.app.intent != .none or
            runner.app.palette.providers.wanted != null or
            runner.app.host_status.action != .none or local_due or
            export_request != null or image_opened or storage_changed or
            github_changed or terminal_changed or plan_exported or runner.app.plan.read_pending;
        try runner.perform();
        return busy or runner.app.subagent_diff.take_redraw();
    }

    // Scripts start after the initial attempt, whether it attached or drew an error.
    fn wait_for_initial_host(runner: *Runner) !void {
        const initial_wait_ms = 16_000;
        for (0..initial_wait_ms / SETTLE_POLL_MS) |_| {
            if (runner.app.host_status.state != .starting) return;
            try runner.sleep(SETTLE_POLL_MS);
            _ = try runner.step();
        }
    }

    /// Frames until one asks for no other (at most SETTLE_MS).
    fn settle(runner: *Runner) !void {
        const start = runner.now_ms();
        const frames_max = headless.SETTLE_MS / SETTLE_POLL_MS + 1;
        for (0..frames_max) |frame| {
            if (!try runner.step()) return;
            if (frame + 1 >= SETTLE_FRAMES_MIN and
                runner.now_ms() - start >= headless.SETTLE_MS) return;
            try runner.sleep(SETTLE_POLL_MS);
        }
    }

    const Until = union(enum) {
        drawn: struct { target: Target, count: u16 },
        gone: Target,
        idle,
        sent: CommandType,
        /// The sidebar lists the open session.
        listed,
        /// The open session's id ends with this text.
        session: []const u8,
        time,
    };

    /// Frames until the condition holds; false: the time ran out.
    fn wait_until(runner: *Runner, until: Until, timeout_ms: u32) !bool {
        const start = runner.now_ms();
        const frames_max = timeout_ms / POLL_MS + 2;
        for (0..frames_max) |_| {
            _ = try runner.step();
            const done = switch (until) {
                .drawn => |item| runner.count(item.target) >= item.count,
                .gone => |target| runner.count(target) == 0,
                .idle => !runner.app.turn_running(),
                .sent => |command| runner.first_sent(command) != null,
                .listed => listed: {
                    const id = runner.app.current() orelse break :listed false;
                    break :listed runner.app.find_session(id) != null;
                },
                .session => |suffix| session: {
                    const id = runner.app.current() orelse break :session false;
                    break :session std.mem.endsWith(u8, id, suffix);
                },
                .time => false,
            };
            if (done) return true;
            if (runner.now_ms() - start >= timeout_ms) return false;
            try runner.sleep(POLL_MS);
        }
        return false;
    }

    // The scripted link.

    /// What the frame asks, as the agent command it stands for: logged for `agent-expect`.
    const Asked = struct {
        command: ?CommandType = null,
        /// The answer of a `respond`, as JSON.
        decision: []const u8 = "",
        request: []const u8 = "",
        /// The pick moves the launch session to the native agent (`moves`): no command.
        move: bool = false,
    };

    fn log_prompt(runner: *Runner, body: []const u8, steer: bool) !Asked {
        const arena = runner.arena_state.allocator();
        const input = try runner.app.composer.input_for(arena, body);
        const line = try arena.print("{f}", .{std.json.fmt(.{
            .type = "prompt",
            .message = input.text,
            .images = input.images,
            .streamingBehavior = if (steer) @as(?[]const u8, "steer") else null,
        }, .{ .emit_null_optional_fields = false })});
        try runner.log_sent(.prompt, line);
        return .{ .command = .prompt };
    }

    fn log_compact(runner: *Runner) !Asked {
        try runner.log_sent(.compact, "{\"type\":\"compact\"}");
        return .{ .command = .compact };
    }

    /// Logs the frame's intent as the agent command it stands for. Null: it sends none.
    fn log_intent(runner: *Runner) !Asked {
        const arena = runner.arena_state.allocator();
        const app = runner.app;
        switch (app.intent) {
            .compact => return runner.log_compact(),
            .compress => {
                if (app.current() == null) return .{};
                // Like link.silent_command: no draft text or attachments.
                try runner.log_sent(.prompt, "{\"type\":\"prompt\",\"message\":\"/compact\"}");
                return .{ .command = .prompt };
            },
            .submit => {
                const typed = app.composer.text();
                if (std.mem.trim(u8, typed, " \t\r\n").len == 0) return .{};
                if (app.composer.editing != .none) {
                    if (app.composer.editing == .steer and app.turn_running()) {
                        return runner.log_prompt(typed, true);
                    }
                    return .{};
                }
                if (ymir_app.Btw.command(typed)) |question| {
                    if (app.current() == null or question.len == 0) return .{};
                    return runner.log_prompt(question, false);
                }
                if (link.is_compact(typed)) return runner.log_compact();
                switch (ymir_app.SandboxView.parse_command(typed)) {
                    .not_command => {},
                    .invalid => return .{},
                    .set => return runner.log_prompt(typed, false),
                }
                const steer = app.turn_running() and app.intent.submit == .steer;
                if (app.turn_running() and !steer) return .{};
                return runner.log_prompt(typed, steer);
            },
            .send_prompt => {
                const body = app.direct_prompt_text();
                if (std.mem.trim(u8, body, " \t\r\n").len == 0) return .{};
                if (app.turn_running()) return .{};
                return runner.log_prompt(body, false);
            },
            .start_chat => {
                const body = app.start_worktree.draft();
                if (std.mem.trim(u8, body, " \t\r\n").len == 0) return .{};
                return runner.log_prompt(body, false);
            },
            .interrupt => {
                if (app.current() == null) return .{};
                const command: CommandType = if (app.command_running()) .abort_bash else .abort;
                // Stop takes back the pending steers first, as the agent's RPC clients do.
                if (command == .abort) {
                    try runner.log_sent(.clear_queue, "{\"type\":\"clear_queue\"}");
                }
                try runner.log_sent(command, try arena.print("{{\"type\":\"{t}\"}}", .{command}));
                return .{ .command = command };
            },
            .respond => |answer| {
                if (app.current() == null) return .{};
                const request = try arena.dupe(u8, app.card.request());
                const index = app.timeline.find(request) orelse return .{};
                const row = app.timeline.row(index);
                const decision = try card_file.decision_json(arena, &app.card, row, answer);
                const decision_text = try std.json.Stringify.valueAlloc(arena, decision, .{});
                const format = "{{\"type\":\"extension_ui_response\",\"id\":{f},\"value\":{s}}}";
                const line = try arena.print(format, .{
                    std.json.fmt(request, .{}),
                    decision_text,
                });
                try runner.log_sent(.extension_ui_response, line);
                return .{
                    .command = .extension_ui_response,
                    .decision = decision_text,
                    .request = request,
                };
            },
            .palette_load => {
                try runner.log_sent(.get_commands, "{\"type\":\"get_commands\"}");
                return .{ .command = .get_commands };
            },
            // An open asks the host for the session's history.
            .open, .restart_session, .leave_late_prompt => {
                try runner.log_sent(.get_messages, "{\"type\":\"get_messages\"}");
                return .{ .command = .get_messages };
            },
            // The agent cannot hand one steer back: it gives back all of them.
            .queue_action => |action| {
                if (action.source == .local) {
                    const sends = action.kind == .send or action.kind == .start;
                    if (!sends or app.composer.editing != .none) return .{};
                    const queue = app.local_queue() orelse return .{};
                    const index = queue.find(action.key) orelse return .{};
                    return runner.log_prompt(queue.text(index), app.turn_running());
                }
                if (action.kind == .send or action.kind == .start) return .{};
                if (app.current() == null) return .{};
                try runner.log_sent(.clear_queue, "{\"type\":\"clear_queue\"}");
                return .{ .command = .clear_queue };
            },
            .retry_turn => |prompt_row| {
                if (prompt_row < app.timeline.row_count()) {
                    const row = app.timeline.row(prompt_row);
                    if (row.kind == .user_message and !row.automatic and
                        std.mem.trim(u8, row.body, " \t\r\n").len > 0)
                    {
                        return runner.log_prompt(row.body, false);
                    }
                }
                return .{};
            },
            .write_setting => |chosen| return runner.log_setting(chosen),
            .none,
            .subagent_read,
            .subagent_poll,
            .older_items,
            .create,
            .open_hub,
            .fork_session,
            .start_worktree,
            .open_worktree,
            .held_continue,
            .held_open,
            .continue_command,
            .stop_turn,
            .remove_skill,
            .inject_skill,
            .load_diff,
            .find_files,
            .list_paths,
            .read_path,
            .find_symbols,
            .find_symbol_nav,
            .grammars_status,
            .grammars_install,
            .grammars_never,
            .end_request,
            .end_session,
            .read_plan,
            .cancel_dialogs,
            .quit_pause_subagents,
            .subagent_resume,
            .cleanup_request,
            .rename_session,
            .refresh_projects,
            .set_subagent_model,
            => return .{},
            .btw => |which| {
                const current = app.current() orelse return .{};
                const parent = app.btw.parent_of(current);
                if (app.btw.side_of(parent)) |side| {
                    if (std.mem.eql(u8, side, current)) return .{};
                }
                _ = which;
                try runner.log_sent(.get_messages, "{\"type\":\"get_messages\"}");
                return .{ .command = .get_messages };
            },
            .btw_leave,
            .btw_close,
            => return .{},
        }
    }

    const SettingChoice = @FieldType(ymir_app.app.Intent, "write_setting");

    fn log_setting(runner: *Runner, chosen: SettingChoice) !Asked {
        const app = runner.app;
        if (app.current() == null) return .{};
        const write = app.palette.write_of(chosen) orelse return .{};
        if (write.value != .string) return .{};
        const value = write.value.string;
        const arena = runner.arena_state.allocator();
        const Key = enum { model, thinking, mode };
        const key = std.meta.stringToEnum(Key, write.key) orelse return .{};
        if (key == .model) {
            if (runner.moves(write.scope, value)) return .{ .move = true };
            const provider, const id = std.mem.cutScalar(u8, value, '/') orelse return .{};
            const line = try arena.print("{f}", .{std.json.fmt(.{
                .type = "set_model",
                .provider = provider,
                .modelId = id,
            }, .{})});
            try runner.log_sent(.set_model, line);
            return .{ .command = .set_model };
        }
        if (key == .thinking) {
            const line = try arena.print("{f}", .{std.json.fmt(.{
                .type = "set_thinking",
                .level = value,
            }, .{})});
            try runner.log_sent(.set_thinking, line);
            return .{ .command = .set_thinking };
        }
        // The script's agent oracle speaks in prompt records; the app writes a setting.
        const message = try arena.print("/ymir-mode {s}", .{value});
        const line = try arena.print("{f}", .{std.json.fmt(.{
            .type = "prompt",
            .message = message,
            .streamingBehavior = "steer",
        }, .{})});
        try runner.log_sent(.prompt, line);
        return .{ .command = .prompt };
    }

    /// A pending steer the agent gave back, as after `queue/cancel`: Edit and Back to queue
    /// keep it in the local queue (Edit also in the composer), Remove drops it.
    fn take_back(runner: *Runner, action: @FieldType(ymir_app.app.Intent, "queue_action")) !void {
        const app = runner.app;
        const session = app.current() orelse return;
        if (app.composer.editing != .none) return;
        if (action.source == .local) {
            const queue = app.local_queue() orelse return;
            const index = queue.find(action.key) orelse return;
            switch (action.kind) {
                .edit => {
                    if (index >= queue.shown()) queue.all = true;
                    try ymir_app.queue_link.edit_local(app, queue, index);
                },
                .remove => queue.remove(index, .local),
                .send, .start => {
                    if (app.turn_running()) {
                        const arena = runner.arena_state.allocator();
                        const body = queue.text(index);
                        const input = try app.composer.input_for(arena, body);
                        try ymir_app.queue_link.record_steer(app, queue, input.text, body);
                    }
                    queue.remove(index, .local);
                },
                .back, .cancel_edit, .move_up, .move_down => {},
            }
            return;
        }
        if (action.kind == .send or action.kind == .start) return;
        const q = &app.pending;
        const i = q.find(action.key) orelse return;
        const arena = runner.arena_state.allocator();
        if (action.kind != .remove) {
            if (q.modes[i] != .steer) return;
            var edit_body: []const u8 = try arena.dupe(u8, q.text(i));
            const local = try app.queues.get(app.gpa, session);
            var edit_key: @TypeOf(action.key) = .none;
            var follow_ups: std.ArrayList(u8) = .empty;
            for (0..q.count) |row_idx| {
                const row_text = q.text(@intCast(row_idx));
                if (q.modes[row_idx] == .steer) {
                    const restored = try local.take_steered_raw(
                        arena,
                        row_text,
                        &app.composer.images,
                    );
                    const body = restored orelse row_text;
                    try local.reserve_prompt(app.gpa, body);
                    const key = local.push_pulled(body);
                    if (row_idx == i) {
                        edit_key = key;
                        if (restored) |r| edit_body = r;
                    }
                } else {
                    if (follow_ups.items.len > 0) try follow_ups.appendSlice(arena, "\n\n");
                    try follow_ups.appendSlice(arena, row_text);
                }
            }
            if (follow_ups.items.len > 0) {
                var cont = false;
                app.composer.restore(runner.gpa, &follow_ups, &cont);
            }
            if (action.kind == .edit and edit_key != .none) {
                try ymir_app.queue_link.prepare_edit(app, edit_body);
                app.composer.begin_edit(runner.gpa, .{ .steer = edit_key }, edit_body);
                app.focus = .composer;
            }
            q.reset();
            return;
        }
        q.remove(i, .remote);
    }

    /// Takes the Files host's `x-ymir/fs/exists` reply when it came: the link asks it async, and
    /// the app's drain keeps only replies tagged with the current session, which this host's
    /// session is not.
    fn take_paths_answer(app: *App, client: *Client, arena: Allocator) !void {
        try client.poll_async_ready();
        const view = client.peek_async_kind(.fs_exists) orelse return;
        const found = client.take_async(
            arena,
            view.id,
            .@"x-ymir/fs/exists",
        ) catch |err| switch (err) {
            error.Remote, error.Timeout => return app.paths.refuse_asked(),
            else => |other| return other,
        };
        try app.paths.receive(app.gpa, found.paths);
    }
    /// `perform` on the real host while `refuse-items` waits: a read of older items carries the
    /// cursor 0, which the host refuses.
    fn perform_refused(runner: *Runner, real: *HostConnection) void {
        const app = runner.app;
        const arena = runner.arena_state.allocator();
        const timeline = &app.timeline;
        const asks = app.intent == .older_items and app.intent.older_items == .session;
        const session = app.current() orelse "";
        const tag: u8 = @backingInt(@as(@TypeOf(app.intent.older_items), .session));
        const cursor = timeline.history_bytes;
        const swap = asks and timeline.history_len > 0 and
            !real.client.has_async_tag_u8(.session_items, session, tag);
        if (swap) @memset(timeline.history_bytes[0..timeline.history_len], '0');
        real.perform(app, arena, runner.now_ms());
        if (!swap) return;
        timeline.history_bytes = cursor;
        if (real.client.has_async_tag_u8(.session_items, session, tag)) runner.items_refusals -= 1;
    }

    /// Logs what the frame asks as the agent command it stands for, then does it: on the real
    /// host through the app's link, else here.
    fn perform(runner: *Runner) !void {
        const arena = runner.arena_state.allocator();
        const app = runner.app;
        if ((app.intent == .submit or app.intent == .send_prompt) and app.current() == null and
            runner.real == null)
        {
            try runner.new_session();
        }
        const asked = try runner.log_intent();
        if (asked.command) |command| {
            if (runner.refused(command)) {
                _ = app.take_intent();
                return;
            }
        }
        if (runner.real) |real| {
            if (runner.items_refusals > 0) return runner.perform_refused(real);
            real.perform(app, arena, runner.now_ms());
            return;
        }
        if (app.host_status.action == .restart) {
            app.host_status.action = .none;
            app.host_status.confirm = false;
            app.host_status.state = .online;
            const was_wire = runner.simulated_host_wire;
            runner.simulated_host_build_len = 0;
            runner.simulated_host_wire = false;
            if (was_wire) {
                try runner.log_sent(.get_state, "{\"type\":\"get_state\"}");
            }
            if (runner.scripted_current()) |open| {
                try runner.open_session(open, .existing);
            }
        }
        if (app.intent == .none) {
            if (app.local_queue()) |q| {
                if (q.due and q.count > 0 and !app.turn_running() and
                    !app.command_running() and app.composer.editing == .none)
                {
                    q.due = false;
                    const body = try arena.dupe(u8, q.text(0));
                    _ = try runner.log_prompt(body, false);
                    q.remove(0, .local);
                }
            }
        }
        if (app.settings_window.fff.take_command()) |command| switch (command) {
            .status => app.settings_window.fff.accept(.{ .local = .{
                .version = "0.11.0",
                .installed = false,
                .loads = true,
            } }),
            .check, .install, .previous => app.settings_window.fff.accept(null),
        };
        // A prompt starts the launch session's first turn: from now on it cannot move.
        if ((app.intent == .submit or app.intent == .send_prompt) and asked.command == .prompt and
            runner.backend == .claude_code_cold and runner.launch_backends() != null)
        {
            runner.backend = .claude_code;
        }
        const intent = app.take_intent();
        _ = app.grammars.take_census_wanted(app.project_root());
        // A chat path chip is a file chip when the Files host has the file.
        if (runner.files_host) |host| {
            try take_paths_answer(app, host.client, arena);
            try link.paths_exist(app, host.client, arena, host.session);
        }
        switch (intent) {
            .none,
            .fork_session,
            // The scripted host has no `turn/start` reply that comes late.
            .leave_late_prompt,
            .grammars_status,
            .grammars_install,
            .grammars_never,
            .subagent_poll,
            => {},
            .subagent_read => try runner.load_scripted_subagent(arena),
            .set_subagent_model => |pick| try runner.perform_scripted_set_subagent_model(
                arena,
                pick,
            ),
            // The scripted host does not serve `session/close`.
            .end_request, .end_session => app.end_taken = null,
            .cancel_dialogs => app.pending_dialog_cancels.clear(),
            .quit_pause_subagents => {
                for (0..app.subagents.count) |i| {
                    if (app.subagents.states[i] == .running or app.subagents.states[i] == .queued) {
                        const id = app.subagents.session_id(@intCast(i));
                        try append_unique_id(runner.gpa, &runner.paused_subagents, id);
                        app.subagents.states[i] = .sleeping;
                        app.subagents.meta[i].paused = true;
                    }
                }
                app.quit_dialog.pause_completed();
            },
            .subagent_resume => try runner.perform_scripted_subagent_resume(arena),
            .cleanup_request => try runner.perform_scripted_cleanup(arena),
            .interrupt => {
                if (!app.command_running() and app.turn_running()) {
                    try ymir_app.queue_link.exited(app);
                }
            },
            // The scripted host, as the server, does not serve `skills/set`.
            .compact,
            .compress,
            .held_continue,
            .held_open,
            .continue_command,
            .stop_turn,
            .start_worktree,
            .open_worktree,
            .refresh_projects,
            .remove_skill,
            .inject_skill,
            .older_items,
            => {},
            .btw => |which| _ = try runner.scripted_btw_open(arena, which),
            .btw_leave => try runner.scripted_btw_leave(arena),
            .btw_close => try runner.scripted_btw_close(arena),
            .rename_session => {
                // The scripted equivalent of the host's session/update. Rename the target,
                // not the session on screen: a closed sidebar row can also be renamed.
                const id = app.pending_rename_id orelse return;
                defer app.pending_rename_id = null;
                defer app.pending_rename_len = 0;
                const index = runner.scripted_find(id.get()) orelse return;
                const name = app.pending_rename_title[0..app.pending_rename_len];
                const line = try std.json.Stringify.valueAlloc(arena, .{
                    .type = CommandType.set_session_name,
                    .session = id.get(),
                    .name = name,
                }, .{});
                try runner.log_sent(.set_session_name, line);
                if (runner.refused(.set_session_name)) return;
                // Replay the update after the original fixture title on the next session/read.
                const update = try arena.print("{f}\n", .{std.json.fmt(.{
                    .jsonrpc = "2.0",
                    .method = "event",
                    .params = .{
                        .session = id.get(),
                        .type = "session.updated",
                        .data = .{ .title = name },
                    },
                }, .{})});
                try runner.deliver(index, update);
            },
            .load_diff => try runner.load_scripted_diff(arena),
            .queue_action => |action| try runner.take_back(action),
            // The scripted host takes the write, as the real one takes a valid one.
            .write_setting => |chosen| {
                if (chosen == .context) {
                    const settings = app.palette.schema.context orelse return;
                    var object: std.json.ObjectMap = .empty;
                    if (settings.at) |at| try object.put(arena, "at", .{ .integer = at });
                    if (settings.keep) |keep| try object.put(arena, "keep", .{ .integer = keep });
                    const value = try link.edit_context(
                        arena,
                        .{ .object = object },
                        chosen.context,
                    );
                    app.take_setting(.{ .key = "context", .value = value, .scope = .global });
                    return;
                }
                if (chosen == .model_tools) {
                    const edit = chosen.model_tools;
                    const tools = &app.palette.model_tools;
                    const current: wire.Value = if (edit == .model)
                        try tools.object(arena)
                    else
                        .null;
                    const value = try link.edit_model_tools(arena, current, edit);
                    switch (edit) {
                        .default => tools.take_default(value),
                        .model => tools.take_models(value),
                    }
                    return;
                }
                const write = app.palette.write_of(chosen) orelse return;
                const key = try arena.dupe(u8, write.key);
                const value: wire.Value = switch (write.value) {
                    .string => |name| .{ .string = try arena.dupe(u8, name) },
                    else => |other| other,
                };
                const Key = enum { mode };
                const is_mode = std.meta.stringToEnum(Key, key) == .mode;
                const cur_id = if (app.current()) |cur| try arena.dupe(u8, cur) else null;
                const scope: wire.WriteScope = if (is_mode and cur_id != null and
                    app.btw.is_side(cur_id.?)) .session else write.scope;
                app.take_setting(.{ .key = key, .value = value, .scope = scope.layer() });
                if (runner.scripted_current()) |open_idx| {
                    try runner.setting_value_update(open_idx, scope, key, value);
                }
                if (is_mode and cur_id != null and !app.btw.is_side(cur_id.?)) {
                    try runner.lower_scripted_btw_mode(cur_id.?, value);
                }
                if (asked.move) try runner.move_native();
            },
            .palette_load => try runner.fill_palette(),
            .list_paths => if (runner.files_host) |host| {
                try runner.list_project_paths(arena, host.client, host.session);
            } else {
                app.files.result = .{ .failed = .unavailable };
            },
            .read_path => if (runner.files_host) |host| {
                try link.read_path(app, host.client, arena, host.session);
            } else app.files.missing(),
            .read_plan => {
                _ = app.plan.take_read();
                try runner.apply_scripted_plan(arena);
            },
            .find_files => if (runner.files_host) |host| {
                try link.find_files_for(app, host.client, arena, host.session);
            } else {
                app.mention.asked = true;
                try app.mention.set_paths(runner.gpa, app.mention.query(), &.{});
            },
            .find_symbols => {
                app.mention.asked = true;
                try app.mention.set_symbols(
                    runner.gpa,
                    app.mention.mention_path(),
                    app.mention.query(),
                    .{ .state = .unavailable },
                );
            },
            .find_symbol_nav => if (runner.files_host) |host| {
                try link.find_symbol_nav_for(app, host.client, arena, host.session);
            } else if (app.pending_symbol_nav) |nav| {
                app.pending_symbol_nav = null;
                app.open_chip_file(null, nav.path(), null);
            },
            .open => |index| {
                const pending = app.side.pending;
                app.side.pending = null;
                if (index >= app.session_count()) return;
                const session = runner.scripted_find(app.session_id(index)) orelse return;
                try runner.open_session(session, .existing);
                if (pending) |pending_run| {
                    if (app.subagents.find(pending_run.get())) |subagent| app.open_subagent(
                        @backingInt(subagent),
                    );
                }
            },
            .restart_session => {
                const current = app.current() orelse return;
                const session = runner.scripted_find(current) orelse return;
                try runner.open_session(session, .existing);
            },
            .open_hub => {},
            .create => try runner.new_session(),
            .start_chat => {
                const body = try arena.dupe(u8, app.start_worktree.draft());
                try runner.new_session();
                app.start_worktree.clear_draft();
                if (asked.command != null) if (app.current()) |cur| app.btw.mark_asked(cur, body);
            },
            .submit => |mode| {
                if (app.composer.editing != .none) {
                    const editing = app.composer.editing;
                    try ymir_app.queue_link.save_local(app);
                    if (editing == .steer and app.turn_running() and asked.command == .prompt) {
                        if (app.local_queue()) |q| {
                            if (q.find(editing.steer)) |idx| {
                                const body = q.text(idx);
                                const input = try app.composer.input_for(arena, body);
                                try ymir_app.queue_link.record_steer(app, q, input.text, body);
                                q.remove(idx, .local);
                            }
                        }
                    }
                    return;
                }
                if (app.turn_running() and mode == .queue and asked.command == null and
                    std.mem.trim(u8, app.composer.text(), " \t\r\n").len != 0)
                {
                    const session = app.current() orelse return;
                    return ymir_app.queue_link.enqueue(app, session, .queue);
                }
                const typed_raw = app.composer.text();
                switch (ymir_app.SandboxView.parse_command(typed_raw)) {
                    .not_command => {},
                    .invalid => {
                        app.composer.set_notice(.failure, "Usage: /ymir-sandbox on|off", .{});
                        return;
                    },
                    .set => |sb_mode| {
                        app.sandbox_view.apply_write(.session, .sandbox, .{ .sandbox = sb_mode });
                        const eff = app.sandbox_view.combine_layers();
                        app.status.set_setting(.{
                            .key = "sandbox",
                            .value = .{ .string = eff.sandbox.wire_str() },
                        });
                        const msg = if (eff.sandbox == .on)
                            ymir_app.security_flow.SANDBOX_CMD_ON
                        else
                            ymir_app.security_flow.SANDBOX_CMD_OFF;
                        app.composer.sent();
                        app.composer.set_notice(.info, "{s}", .{msg});
                        return;
                    },
                }
                if (ymir_app.Btw.command(typed_raw)) |question| {
                    if (app.current() == null) {
                        app.composer.set_notice(.failure, "{s}", .{ymir_app.Btw.TEXT_FIRST});
                        return;
                    }
                    const asked_input = try app.composer.input_for(arena, question);
                    const kept = try arena.dupe(u8, typed_raw);
                    app.composer.sent();
                    if (!try runner.scripted_btw_open(arena, .side)) {
                        app.composer.set_text(kept);
                        return;
                    }
                    if (asked_input.text.len == 0) return;
                    if (app.current()) |side| app.btw.mark_asked(side, asked_input.text);
                    return;
                }
                if (asked.command == null) return;
                const sent_input = try app.composer.input_for(arena, typed_raw);
                if (asked.command != .compact) {
                    if (runner.scripted_current()) |open| try runner.start_session(open);
                }
                if (asked.command == .prompt and app.turn_running() and mode == .steer) {
                    if (app.current()) |session| {
                        const q = try app.queues.get(app.gpa, session);
                        const body = app.composer.text();
                        const input = try app.composer.input_for(arena, body);
                        try ymir_app.queue_link.record_steer(app, q, input.text, body);
                    }
                }
                if (asked.command == .bash) app.set_shell_item("headless-command");
                if (asked.command == .prompt) {
                    if (app.current()) |cur| {
                        app.btw.mark_asked(cur, sent_input.text);
                        ymir_app.queue_link.follow_sent(app, cur);
                    }
                }
                app.composer.sent();
            },
            .send_prompt => {
                const raw = app.direct_prompt_text();
                const body = try arena.dupe(u8, raw);
                app.clear_direct_prompt();
                if (app.turn_running() and asked.command == null and
                    std.mem.trim(u8, body, " \t\r\n").len != 0)
                {
                    const session = app.current() orelse return;
                    return ymir_app.queue_link.enqueue_text(app, session, body, .queue);
                }
                if (asked.command == null) return;
                if (runner.scripted_current()) |open| try runner.start_session(open);
                if (app.current()) |cur| {
                    app.btw.mark_asked(cur, body);
                    ymir_app.queue_link.follow_sent(app, cur);
                }
            },
            .retry_turn => {
                if (asked.command == null) return;
                if (runner.scripted_current()) |open| try runner.start_session(open);
                if (app.current()) |cur| ymir_app.queue_link.follow_sent(app, cur);
            },
            .respond => {
                const open = runner.scripted_current() orelse return;
                if (asked.command == null) return;
                app.card.answered = true;
                var lines: Writer.Allocating = .init(arena);
                const list = &runner.script.events;
                const id = try arena.dupe(u8, runner.scripted_id(open));
                const translator = &runner.scripted.items(.translator)[open];
                try translator.resolved(id, list, asked.request, asked.decision, &lines.writer);
                try runner.deliver(open, lines.written());
            },
        }
        if (app.plan.take_read()) try runner.apply_scripted_plan(arena);
        if (app.palette.providers.take_wanted()) |call| {
            runner.perform_scripted_providers(call);
        }
        try runner.poll_scripted_subagent_diffs(arena);
    }

    fn fill_scripted_providers(
        runner: *Runner,
        call: ymir_app.settings_providers.Call,
        message: []const u8,
    ) void {
        var list: [SCRIPTED_PROVIDERS.len]wire.ProviderInfo = SCRIPTED_PROVIDERS;
        for (&list, runner.scripted_provider_keys) |*item, key_state| {
            item.key = key_state;
        }
        var custom: [8]wire.CustomProvider = undefined;
        for (0..runner.scripted_custom_count) |i| {
            custom[i] = .{
                .name = runner.scripted_custom_names[i][0..runner.scripted_custom_name_lens[i]],
                .url = runner.scripted_custom_urls[i][0..runner.scripted_custom_url_lens[i]],
            };
        }
        runner.app.palette.providers.fill(.{
            .env_file = "~/.ymir/env",
            .providers = &list,
            .custom = custom[0..runner.scripted_custom_count],
            .claude = .{ .known = true, .logged_in = false },
            .message = message,
        }, call);
    }

    fn perform_scripted_providers(
        runner: *Runner,
        call: ymir_app.settings_providers.Call,
    ) void {
        const page = &runner.app.palette.providers;
        switch (call) {
            .list => runner.fill_scripted_providers(.list, ""),
            .set => |index| {
                const target_id = page.id(index);
                var message: []const u8 = "Checked and saved";
                for (SCRIPTED_PROVIDERS, 0..) |item, i| {
                    if (std.mem.eql(u8, item.id, target_id)) {
                        runner.scripted_provider_keys[i] = .file;
                        if (!item.verify) {
                            message = "Saved (this provider has nothing ymir can check it with)";
                        }
                        break;
                    }
                }
                runner.fill_scripted_providers(.{ .set = index }, message);
            },
            .remove => |index| {
                const target_id = page.id(index);
                for (SCRIPTED_PROVIDERS, 0..) |item, i| {
                    if (std.mem.eql(u8, item.id, target_id)) {
                        runner.scripted_provider_keys[i] = .none;
                        break;
                    }
                }
                runner.fill_scripted_providers(.{ .remove = index }, "Key removed");
            },
            .custom_save => {
                const url = page.custom_url();
                const name = page.custom_name();
                if (std.mem.find(u8, url, "127.0.0.1:9") != null or
                    (!std.mem.startsWith(u8, url, "http://") and
                        !std.mem.startsWith(u8, url, "https://")))
                {
                    page.refused("The provider refused it (connection refused)");
                    return;
                }
                if (runner.scripted_custom_count < runner.scripted_custom_names.len) {
                    const slot = runner.scripted_custom_count;
                    const n_take = @min(name.len, runner.scripted_custom_names[slot].len);
                    const u_take = @min(url.len, runner.scripted_custom_urls[slot].len);
                    @memcpy(runner.scripted_custom_names[slot][0..n_take], name[0..n_take]);
                    runner.scripted_custom_name_lens[slot] = @intCast(n_take);
                    @memcpy(runner.scripted_custom_urls[slot][0..u_take], url[0..u_take]);
                    runner.scripted_custom_url_lens[slot] = @intCast(u_take);
                    runner.scripted_custom_count += 1;
                }
                runner.fill_scripted_providers(.custom_save, "Checked and saved");
            },
            .custom_remove => {
                const target = page.custom_remove_name();
                var write: u8 = 0;
                for (0..runner.scripted_custom_count) |i| {
                    const len = runner.scripted_custom_name_lens[i];
                    const existing = runner.scripted_custom_names[i][0..len];
                    if (std.mem.eql(u8, existing, target)) continue;
                    if (write != i) {
                        runner.scripted_custom_names[write] = runner.scripted_custom_names[i];
                        runner.scripted_custom_name_lens[write] = len;
                        runner.scripted_custom_urls[write] = runner.scripted_custom_urls[i];
                        const url_len = runner.scripted_custom_url_lens[i];
                        runner.scripted_custom_url_lens[write] = url_len;
                    }
                    write += 1;
                }
                runner.fill_scripted_providers(.custom_remove, "Removed");
            },
            .models => page.fill_models(.{ .models = &.{}, .message = "" }),
            .sign_in, .cancel, .sign_out => page.refused("No open session"),
        }
    }

    /// An armed `agent-fail` refuses this command: the composer shows the error.
    fn refused(runner: *Runner, command: CommandType) bool {
        const span = runner.fails.get(command) orelse return false;
        runner.fails.set(command, null);
        runner.app.composer.set_notice(.failure, "{s}", .{runner.text(span)});
        return true;
    }

    fn log_sent(runner: *Runner, command: CommandType, line: []const u8) !void {
        if (runner.sent.len >= SENT_MAX) {
            const format = "the app sent more than {d} commands";
            return runner.fail(std.fmt.comptimePrint(format, .{SENT_MAX}));
        }
        const start: u32 = @intCast(runner.sent_bytes.items.len);
        try runner.sent_bytes.appendSlice(runner.gpa, line);
        const sent: Sent = .{ .command = command, .start = start, .len = @intCast(line.len) };
        try runner.sent.append(runner.gpa, sent);
    }

    fn sent_text(runner: *const Runner, index: u32) []const u8 {
        const start = runner.sent.items(.start)[index];
        const len = runner.sent.items(.len)[index];
        return runner.sent_bytes.items[start..][0..len];
    }

    fn first_sent(runner: *const Runner, command: CommandType) ?u32 {
        const commands = runner.sent.items(.command);
        const consumed = runner.sent.items(.consumed);
        for (commands, consumed, 0..) |item, done, index| {
            if (item == command and !done) return @intCast(index);
        }
        return null;
    }

    /// One wire line the translator wrote; null: not a message.
    fn decode_line(runner: *Runner, line: []const u8) !?ymir_client.Message {
        const arena = runner.arena_state.allocator();
        return ymir_client.client.decode_message(arena, line) catch |err| switch (err) {
            error.BadMessage => return runner.fail(try runner.scratch().print(
                "the translator wrote a bad line: {s}",
                .{line},
            )),
            error.OutOfMemory => return error.OutOfMemory,
        };
    }

    /// Wire lines into the app, as `link.read_host` gives a host's.
    fn apply_lines(runner: *Runner, lines: []const u8) !void {
        const arena = runner.arena_state.allocator();
        var rest = std.mem.splitScalar(u8, lines, '\n');
        while (rest.next()) |line| {
            if (line.len == 0) continue;
            const message = try runner.decode_line(line) orelse continue;
            _ = try link.apply(runner.app, arena, message);
        }
    }

    /// The scripted session that `agent` and `agent-exit` (`word`) go to: the one on screen,
    /// or, when `session` is given, the one whose id ends with it (also in the background).
    fn agent_session(runner: *Runner, word: []const u8, session: headless.Span) !u32 {
        if (runner.real != null) {
            return runner.fail(try runner.scratch().print(
                "{s}: the real host runs the agent",
                .{word},
            ));
        }
        if (session.len > 0) {
            const suffix = runner.text(session);
            for (0..runner.scripted.len) |index| {
                const id = runner.scripted_id(@intCast(index));
                if (std.mem.endsWith(u8, id, suffix)) return @intCast(index);
            }
            const format = "{s}@{s}: no session matches";
            return runner.fail(try runner.scratch().print(format, .{ word, suffix }));
        }
        const current = runner.app.current() orelse
            return runner.fail(try runner.scratch().print("{s}: no session is open", .{word}));
        return runner.scripted_find(current) orelse
            runner.fail(try runner.scratch().print(
                "{s}: the open session is not scripted",
                .{word},
            ));
    }

    fn scripted_btw_open(
        runner: *Runner,
        arena: Allocator,
        which: ymir_app.Btw.Open,
    ) !bool {
        const app = runner.app;
        const current = app.current() orelse {
            app.composer.set_notice(.failure, "{s}", .{ymir_app.Btw.TEXT_FIRST});
            return false;
        };
        const parent = try arena.dupe(u8, app.btw.parent_of(current));
        if (app.btw.side_of(parent)) |known| {
            const side = try arena.dupe(u8, known);
            if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
            if (!std.mem.eql(u8, side, current)) {
                const idx = runner.scripted_find(side) orelse return false;
                try runner.open_session(idx, .existing);
            }
            app.focus = .composer;
            return true;
        }
        const parent_idx = runner.scripted_find(parent) orelse return false;
        const parent_mode = runner.scripted.items(.mode)[parent_idx];
        const mode_name = ymir_app.status.SETTINGS[ymir_app.status.MODE_SETTING]
            .values[@backingInt(parent_mode)];
        if (which == .reopen) {
            if (app.btw.last_of(parent)) |last_known| {
                const side = try arena.dupe(u8, last_known);
                if (runner.scripted_find(side)) |side_idx| {
                    try app.btw.reopen(parent, side);
                    try runner.setting_update(side_idx, .session, "mode", mode_name);
                    try runner.open_session(side_idx, .existing);
                    app.btw.set_mode(side, parent_mode);
                    if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
                    app.focus = .composer;
                    return true;
                }
                app.btw.clear_last(parent);
            }
        }
        return runner.fork_scripted_btw(arena, parent_idx, parent, parent_mode);
    }

    fn fork_scripted_btw(
        runner: *Runner,
        arena: Allocator,
        parent_idx: u32,
        parent: []const u8,
        parent_mode: ymir_app.status.Mode,
    ) !bool {
        runner.btw_seq += 1;
        var id_buf: [SESSION_ID_BYTES_MAX]u8 = undefined;
        const side_id = std.fmt.bufPrint(&id_buf, "b_{d}", .{runner.btw_seq}) catch
            return runner.fail("btw id overflow");
        const side_idx = try runner.scripted_add(side_id, false);
        runner.scripted.items(.started)[side_idx] = true;
        runner.scripted.items(.side)[side_idx] = true;
        runner.scripted.items(.mode)[side_idx] = parent_mode;
        try runner.clone_btw_lines(arena, parent_idx, side_idx, side_id);
        try runner.app.btw.set(parent, side_id);
        try runner.open_session(side_idx, .existing);
        runner.app.btw.set_mode(side_id, parent_mode);
        if (runner.app.active_subagent_tab() != null) runner.app.activate_subagent_tab(null);
        runner.app.focus = .composer;
        return true;
    }

    fn clone_btw_lines(
        runner: *Runner,
        arena: Allocator,
        parent_idx: u32,
        side_idx: u32,
        side_id: []const u8,
    ) !void {
        const src_lines = try arena.dupe(u8, runner.scripted.items(.lines)[parent_idx].items);
        var cloned: std.ArrayList(u8) = .empty;
        var rest = std.mem.splitScalar(u8, src_lines, '\n');
        const Method = enum { event };
        const SkipEvent = enum { @"turn.started", @"turn.completed", @"session.updated" };
        var line_count: u32 = 0;
        while (rest.next()) |line| {
            line_count += 1;
            if (line_count > gui.headless_fixture.LINES_MAX) {
                return runner.fail("too many lines in /btw fork");
            }
            if (line.len == 0) continue;
            var parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch
                continue;
            if (parsed != .object) continue;
            const method = parsed.object.get("method") orelse continue;
            if (method != .string or std.meta.stringToEnum(Method, method.string) != .event) {
                continue;
            }
            const params = parsed.object.getPtr("params") orelse continue;
            if (params.* != .object) continue;
            if (params.object.get("type")) |ev_type| {
                if (ev_type == .string and
                    std.meta.stringToEnum(SkipEvent, ev_type.string) != null)
                {
                    continue;
                }
            }
            _ = params.object.swapRemove("seq");
            try params.object.put(arena, "session", .{ .string = side_id });
            const encoded = try std.json.Stringify.valueAlloc(arena, parsed, .{});
            try cloned.appendSlice(arena, encoded);
            try cloned.append(arena, '\n');
        }
        if (cloned.items.len > 0) {
            try runner.deliver(side_idx, cloned.items);
        }
    }

    fn scripted_btw_leave(runner: *Runner, arena: Allocator) !void {
        const app = runner.app;
        if (app.active_subagent_tab() != null) app.activate_subagent_tab(null);
        const current = app.current() orelse return;
        if (!app.btw.is_side(current)) return;
        const parent = try arena.dupe(u8, app.btw.parent_of(current));
        const parent_idx = runner.scripted_find(parent) orelse return;
        try runner.open_session(parent_idx, .existing);
    }

    fn scripted_btw_close(runner: *Runner, arena: Allocator) !void {
        const app = runner.app;
        const current = app.current() orelse return;
        const parent = try arena.dupe(u8, app.btw.parent_of(current));
        const closed = app.btw.close(parent) orelse return;
        const side = try arena.dupe(u8, closed.side());
        if (std.mem.eql(u8, current, side)) {
            if (runner.scripted_find(parent)) |parent_idx| {
                try runner.open_session(parent_idx, .existing);
            }
        }
        _ = app.close_open(side);
    }

    fn lower_scripted_btw_mode(runner: *Runner, parent: []const u8, value: wire.Value) !void {
        const app = runner.app;
        const side_id = app.btw.side_of(parent) orelse return;
        const setting = &ymir_app.status.SETTINGS[ymir_app.status.MODE_SETTING];
        const mode_idx = ymir_app.status.value_index(setting, value) orelse return;
        const new_mode: ymir_app.status.Mode = @fromBackingInt(@intCast(mode_idx));
        const side_idx = runner.scripted_find(side_id) orelse return;
        const side_mode = runner.scripted.items(.mode)[side_idx];
        if (@backingInt(new_mode) >= @backingInt(side_mode)) return;
        try runner.setting_value_update(side_idx, .session, "mode", value);
        app.btw.set_mode(side_id, new_mode);
    }

    /// `fake-model`: the open session runs `provider/model` from now on, as the host's
    /// `settings.updated` of its model says.
    fn fake_model(runner: *Runner, provider: headless.Span, model: headless.Span) !void {
        const index = try runner.agent_session("fake-model", .{});
        const arena = runner.arena_state.allocator();
        const name = try arena.print("{s}/{s}", .{ runner.text(provider), runner.text(model) });
        try runner.setting_update(index, .session, "model", name);
        try runner.settle();
    }

    fn setting_update(
        runner: *Runner,
        index: u32,
        scope: wire.WriteScope,
        key: []const u8,
        value: []const u8,
    ) !void {
        try runner.setting_value_update(index, scope, key, .{ .string = value });
    }

    fn setting_value_update(
        runner: *Runner,
        index: u32,
        scope: wire.WriteScope,
        key: []const u8,
        value: wire.Value,
    ) !void {
        const data: wire.SettingsUpdatedData = .{
            .scope = scope,
            .key = key,
            .value = value,
        };
        const arena = runner.arena_state.allocator();
        const format = "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":" ++
            "{{\"session\":{f},\"type\":\"settings.updated\",\"data\":{f}}}}}\n";
        const line = try arena.print(format, .{
            std.json.fmt(runner.scripted_id(index), .{}),
            std.json.fmt(data, .{}),
        });
        try runner.deliver(index, line);
    }

    /// `host-build`: the app's build (empty: its real one) against the host's, as a link
    /// compares them: a host of another build shows its notice. The app links once, at the
    /// start, so the id holds for this check only.
    fn set_own_build(runner: *Runner, build: []const u8) !void {
        if (runner.real) |real| {
            const own = if (build.len > 0) build else ymir_client.client.BUILD_ID;
            var host = SCRIPTED_HOST;
            host.build = real.server_build[0..real.server_build_len];
            runner.app.composer.clear_notice();
            link.host_notice(runner.app, host, own);
            try runner.settle();
            return;
        }
        if (build.len > 0 and !std.mem.eql(u8, build, ymir_client.client.BUILD_ID)) {
            const len = @min(build.len, runner.simulated_host_build.len);
            @memcpy(runner.simulated_host_build[0..len], build[0..len]);
            runner.simulated_host_build_len = @intCast(len);
            runner.host_stale_active = true;
        } else {
            runner.simulated_host_build_len = 0;
            runner.app.host_status.state = .hidden;
        }
    }

    /// Agent event `event` to scripted session `index`, open or off screen; a lazy session
    /// starts, as at its first prompt.
    fn agent_event(runner: *Runner, index: u32, event: u32) !void {
        const arena = runner.arena_state.allocator();
        try runner.start_session(index);
        var lines: Writer.Allocating = .init(arena);
        const id = try arena.dupe(u8, runner.scripted_id(index));
        const translator = &runner.scripted.items(.translator)[index];
        try translator.translate(runner.gpa, &runner.script.events, event, id, &lines.writer);
        const payload = switch (runner.script.events.get(event)) {
            .message_start, .message_end => if (script_line_timestamp(
                runner.script_source,
                runner.current_line,
            )) |ts_s|
                try inject_item_at(arena, lines.written(), ts_s)
            else
                lines.written(),
            else => lines.written(),
        };
        try runner.deliver(index, payload);
        switch (runner.script.events.get(event)) {
            .response => |response| {
                if (!response.success) return;
                switch (response.command) {
                    .get_available_models => runner.models_event = event,
                    .get_commands => runner.commands_event = event,
                    .get_state => return runner.agent_state(index, runner.script.events.text(
                        response.data,
                    )),
                    else => return,
                }
                try runner.fill_palette();
            },
            .message_start => |item| {
                if (runner.scripted_current() == index and item.loaded_skill.len > 0) {
                    try runner.fill_palette();
                }
            },
            .queue_update => {
                if (std.mem.find(u8, runner.script_source, "# queue_update") != null) {
                    runner.app.queue_update = true;
                }
            },
            else => {},
        }
    }

    fn agent_state(runner: *Runner, index: u32, data: []const u8) !void {
        const State = struct {
            model: ?wire.ModelInfo = null,
            thinkingLevel: ?[]const u8 = null,
            thinkingSource: ?[]const u8 = null,
        };
        const arena = runner.arena_state.allocator();
        const state = std.json.parseFromSliceLeaky(State, arena, data, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        if (state.model) |model| {
            const name = try arena.print("{s}/{s}", .{ model.provider, model.id });
            try runner.setting_update(index, .session, "model", name);
        }
        const level = state.thinkingLevel orelse return;
        const source = state.thinkingSource orelse "";
        const scope = std.meta.stringToEnum(wire.SettingLayer, source);
        switch (scope orelse .default) {
            .session => try runner.setting_update(index, .session, "thinking", level),
            .project => try runner.setting_update(index, .project, "thinking", level),
            .global => try runner.setting_update(index, .global, "thinking", level),
            .default, .project_shared => if (runner.scripted_current() == index) {
                runner.app.take_setting(.{
                    .key = "thinking",
                    .scope = scope,
                    .value = .{ .string = level },
                });
            },
        }
    }

    /// The palette's lists in the fake: the models of the last successful
    /// `get_available_models` response, the commands of the last `get_commands` one.
    fn fill_palette(runner: *Runner) !void {
        const arena = runner.arena_state.allocator();
        const list = &runner.script.events;
        var models: wire.ModelListResult = .{};
        if (runner.launch_backends()) |backends| {
            // A cold claude-code session lists the subscription's models too, as the host does.
            models.models = switch (runner.backend) {
                .claude_code_cold => try std.mem.concat(
                    arena,
                    wire.ModelInfo,
                    &.{ backends.claude_code, backends.subscription },
                ),
                .claude_code => backends.claude_code,
                .native => backends.native,
            };
        } else if (runner.models_event) |event| {
            models = try models_of(arena, list.text(list.get(event).response.data));
        } else if (runner.scripted_current() != null) {
            models.models = SCRIPTED_MODELS;
        }
        const commands = if (runner.commands_event) |event|
            try commands_of(arena, list.text(list.get(event).response.data))
        else
            CollectedCommands{};
        if (runner.scripted_current()) |index| {
            const session = &runner.scripted.items(.translator)[index];
            for (commands.skills) |*skill| skill.on = session.skill_loaded(list, skill.name);
        }
        const context = runner.app.palette.schema.context;
        runner.app.status.set_model_catalog(models.models);
        try runner.app.palette.fill(runner.gpa, .{
            .commands = commands.commands,
            .skills = commands.skills,
        }, models, &SCRIPTED_SETTINGS);
        if (context) |settings| runner.app.palette.schema.context = settings;
        runner.app.palette.model_tools.ready = true;
    }

    // Targets.

    fn match_of(runner: *const Runner, index: u32, target: Target) Match {
        const screen = runner.screen;
        switch (target) {
            .text => |span| {
                const needle = runner.text(span);
                const drawn = screen.text_of(index);
                if (std.mem.eql(u8, drawn, needle)) return .equal;
                if (std.mem.find(u8, drawn, needle) != null) return .contains;
                return .none;
            },
            .exact => |span| {
                const icon = screen.texts.items(.icon)[index];
                const drawn = screen.text_of(index);
                if (icon != .none and std.mem.eql(u8, drawn, icon.glyph())) return .none;
                if (std.mem.eql(u8, drawn, runner.text(span))) return .equal;
                return .none;
            },
            .icon => |id| {
                const icon = icon_of(id);
                if (icon != .none and screen.texts.items(.icon)[index] == icon) return .equal;
                return .none;
            },
            .role, .point => return .none,
        }
    }

    /// True when two adjacent same-line text entries together contain `want` across their boundary.
    fn adjacent_pair_match(runner: *const Runner, first: u32, second: u32, want: []const u8) bool {
        const screen = runner.screen;
        if (screen.texts.items(.icon)[first] != .none or
            screen.texts.items(.icon)[second] != .none) return false;
        const a = screen.texts.items(.box)[first];
        const b = screen.texts.items(.box)[second];
        if (@abs(a.y - b.y) > 2.0) return false;
        if (b.x < a.x or b.x > a.x + a.width + 12.0) return false;
        const ta = screen.text_of(first);
        const tb = screen.text_of(second);
        if (ta.len + tb.len > 512) return false;
        if (std.mem.find(u8, ta, want) != null or std.mem.find(u8, tb, want) != null) return false;
        var buf: [512]u8 = undefined;
        @memcpy(buf[0..ta.len], ta);
        @memcpy(buf[ta.len..][0..tb.len], tb);
        return std.mem.find(u8, buf[0 .. ta.len + tb.len], want) != null;
    }

    /// The drawn texts that match: an exact target or an icon counts equal ones only.
    fn count(runner: *const Runner, target: Target) u32 {
        if (target == .role) return runner.nodes.count(runner.query_of(target.role));
        var total: u32 = 0;
        const order = runner.screen.order.items;
        for (order) |index| {
            if (runner.match_of(index, target) != .none) total += 1;
        }
        if (total == 0 and target == .text and order.len >= 2) {
            const want = runner.text(target.text);
            for (0..order.len - 1) |pos| {
                if (runner.adjacent_pair_match(order[pos], order[pos + 1], want)) total += 1;
            }
        }
        return total;
    }

    /// The `nth` match (from 1): an equal text first, else one that contains it.
    fn find(runner: *const Runner, target: Target, nth: u16) ?u32 {
        var seen: u32 = 0;
        const order = runner.screen.order.items;
        for (order) |index| {
            if (runner.match_of(index, target) != .equal) continue;
            seen += 1;
            if (seen == nth) return index;
        }
        seen = 0;
        for (order) |index| {
            if (runner.match_of(index, target) == .none) continue;
            seen += 1;
            if (seen == nth) return index;
        }
        if (target == .text and order.len >= 2) {
            const want = runner.text(target.text);
            for (0..order.len - 1) |pos| {
                if (!runner.adjacent_pair_match(order[pos], order[pos + 1], want)) continue;
                seen += 1;
                if (seen == nth) return order[pos];
            }
        }
        return null;
    }

    fn query_of(runner: *const Runner, target: headless.RoleTarget) query.Query {
        const name = runner.text(target.name);
        return .{
            .role = target.role,
            .name = if (name.len > 0) name else null,
            .visible = true,
        };
    }

    /// The `nth` visible element (from 1) of a role target.
    fn node_of(runner: *Runner, target: headless.RoleTarget, nth: u16) Failure!query.NodeView {
        const wanted = runner.query_of(target);
        var seen: u32 = 0;
        for (0..runner.nodes.nodes.len) |index| {
            const node = runner.nodes.view(@fromBackingInt(@as(u32, @intCast(index))));
            if (!wanted.matches(node)) continue;
            seen += 1;
            if (seen == nth) return node;
        }
        return runner.fail_not_drawn(.{ .role = target }, nth);
    }

    fn describe(runner: *const Runner, target: Target, w: *Writer) Writer.Error!void {
        switch (target) {
            .text => |span| try w.print("{f}", .{std.json.fmt(runner.text(span), .{})}),
            .exact => |span| try w.print("\"={s}\"", .{runner.text(span)}),
            .icon => |id| try w.print("\"{f}\"", .{id}),
            .role => |role| try w.print("\"@{t}:{s}\"", .{ role.role, runner.text(role.name) }),
            .point => |point| try w.print("{d} {d}", .{ point.x, point.y }),
        }
    }

    fn box_of(runner: *Runner, target: Target, nth: u16) Failure!Rect {
        if (target == .role) return (try runner.node_of(target.role, nth)).rect;
        if (runner.find(target, nth)) |index| return runner.screen.texts.items(.box)[index];
        return runner.fail_not_drawn(target, nth);
    }

    fn fail_not_drawn(runner: *Runner, target: Target, nth: u16) Failure {
        var buffer: [MESSAGE_BYTES_MAX]u8 = undefined;
        var w: Writer = .fixed(&buffer);
        // A longer target keeps what fits.
        write: {
            w.writeAll("not drawn: ") catch break :write;
            runner.describe(target, &w) catch break :write;
            w.print(" #{d}", .{nth}) catch break :write;
        }
        return runner.fail(w.buffered());
    }

    fn point_of(runner: *Runner, at: headless.Locator) Failure!Point {
        const center = switch (at.target) {
            .point => |point| return .{ .x = point.x, .y = point.y },
            .role => |role| (try runner.node_of(role, at.nth)).center(),
            else => (try runner.box_of(at.target, at.nth)).center(),
        };
        return .{ .x = at.x orelse center.x, .y = center.y };
    }

    // Input.

    fn push(runner: *Runner, data: ymui.event.Data) !void {
        try runner.screen.input.events.append(runner.gpa, data);
    }

    fn emit(runner: *Runner, op: ymui.sim.InputOp) !void {
        try runner.screen.input.emit(runner.gpa, op);
    }

    fn pointer(
        runner: *Runner,
        action: headless.PointerAction,
        at: headless.Locator,
        held: headless.Mods,
    ) !void {
        const position = try runner.point_of(at);
        const mods = modifiers_of(held.join(runner.held));
        try runner.emit(.{ .pointer_move = .{ .position = position, .mods = mods } });
        const press: ymui.sim.InputOp.PointerButton = .{ .position = position, .mods = mods };
        switch (action) {
            .move => {},
            .down => try runner.emit(.{ .pointer_press = press }),
            .up => try runner.emit(.{ .pointer_release = press }),
            .click => {
                try runner.emit(.{ .pointer_press = press });
                try runner.emit(.{ .pointer_release = press });
            },
            .rclick => {
                var right = press;
                right.button = .right;
                try runner.emit(.{ .pointer_press = right });
                try runner.emit(.{ .pointer_release = right });
            },
            .dclick => {
                try runner.emit(.{ .pointer_press = press });
                try runner.emit(.{ .pointer_release = press });
                var second = press;
                second.clicks = 2;
                try runner.emit(.{ .pointer_press = second });
                try runner.emit(.{ .pointer_release = second });
            },
        }
        try runner.settle();
    }

    fn drag(runner: *Runner, from: headless.Locator, to: headless.Locator) !void {
        const start = try runner.point_of(from);
        const end = try runner.point_of(to);
        const mods = modifiers_of(runner.held);
        try runner.emit(.{ .pointer_move = .{ .position = start, .mods = mods } });
        try runner.emit(.{ .pointer_press = .{ .position = start, .mods = mods } });
        try runner.settle();
        for (1..DRAG_STEPS + 1) |index| {
            const part: f32 = @as(f32, @floatFromInt(index)) / DRAG_STEPS;
            const position: Point = .{
                .x = start.x + (end.x - start.x) * part,
                .y = start.y + (end.y - start.y) * part,
            };
            const motion: ymui.sim.InputOp.PointerMove = .{
                .position = position,
                .mods = mods,
                .button = .left,
            };
            try runner.emit(.{ .pointer_move = motion });
            try runner.settle();
        }
        try runner.emit(.{ .pointer_release = .{ .position = end, .mods = mods } });
        try runner.settle();
    }

    fn keys(runner: *Runner, range: headless.Range) !void {
        for (runner.script.keys.items[range.start..][0..range.len]) |spec| {
            const all = spec.mods.join(runner.held);
            const mods = modifiers_of(all);
            var key: ymui.sim.InputOp.KeyInput = .{ .code = key_code(spec.key), .mods = mods };
            var typed: [1]u8 = undefined;
            if (spec.key == .char) {
                key.codepoint = spec.char;
                const typing = !all.ctrl and !all.alt and !all.cmd;
                if (typing) {
                    typed[0] = if (all.shift) std.ascii.toUpper(spec.char) else spec.char;
                    key.text = &typed;
                }
            }
            try runner.emit(.{ .key = key });
            try runner.settle();
        }
    }

    fn type_text(runner: *Runner, typed: []const u8) !void {
        const token_marker = "[secret: github_token]";
        const token_field = runner.ctx.find_tag("github_token");
        const inject = runner.github.mode.fixtures == .folder and token_field != null and
            token_field.? == runner.ctx.focus and std.mem.eql(u8, typed, token_marker);
        const bytes = if (inject) "not_a_real_fixture_credential" else typed;
        if (!std.unicode.utf8ValidateSlice(bytes)) return runner.fail("type: not UTF-8");
        try runner.emit(.{ .text = bytes });
        try runner.settle();
    }

    /// The IME's preedit with its cursor at codepoint `cursor` (the end when null).
    fn ime_preedit(runner: *Runner, preedit: []const u8, cursor: ?u32) !void {
        if (!std.unicode.utf8ValidateSlice(preedit)) return runner.fail("ime: not UTF-8");
        const at = if (cursor) |index| gui.input.byte_of_codepoint(preedit, index) else preedit.len;
        try runner.emit(.{ .ime_preedit = .{ .text = preedit, .cursor_bytes = @intCast(at) } });
        try runner.settle();
    }

    /// The last frame's IME area (what the window sends to `SDL_SetTextInputArea`) lies on the
    /// target's line, from its start to just past its end: the candidate window opens at the
    /// caret of the text.
    fn expect_ime(runner: *Runner, target: Target) !void {
        const area = runner.screen.ime orelse return runner.fail("no IME area: no caret");
        const box = try runner.box_of(target, 1);
        const slack: f32 = 4;
        const x: f32 = @floatFromInt(area.x);
        const top: f32 = @floatFromInt(area.y);
        const bottom: f32 = @floatFromInt(area.y + area.h);
        const on_line = top >= box.y - slack and bottom <= box.y + box.height + slack;
        const in_text = x >= box.x - slack and x <= box.x + box.width + slack;
        if (on_line and in_text) return;
        return runner.fail(try runner.scratch().print(
            "IME area {d} {d} {d}x{d} is not at the text {d} {d} {d}x{d}",
            .{ area.x, area.y, area.w, area.h, box.x, box.y, box.width, box.height },
        ));
    }

    fn paste(runner: *Runner, pasted: []const u8) !void {
        try runner.screen.clipboard_set(pasted);
        try runner.emit(.{ .paste = .{ .text = pasted } });
        try runner.settle();
    }

    /// A new offscreen target at this size and density: the frames lay out again.
    fn resize(runner: *Runner, width: f32, height: f32, density: f32) !void {
        if (width < headless.SIDE_MIN or height < headless.SIDE_MIN) {
            return runner.fail("size: too small");
        }
        if (width * density > SURFACE_SIDE_MAX or height * density > SURFACE_SIDE_MAX) {
            return runner.fail("size: too large");
        }
        if (density < 1 or density > gui.window.DENSITY_MAX) {
            const format = "density: 1 to {d} here";
            return runner.fail(try runner.scratch().print(format, .{gui.window.DENSITY_MAX}));
        }
        // A job's texture id names an image of this store.
        runner.image_jobs.deinit(runner.gpa, runner.io);
        runner.image_jobs = .{};
        runner.screen.inner.deinit();
        try runner.screen.inner.init(runner.gpa, runner.io, .{
            .title = "ymir headless",
            .width = @intFromFloat(width),
            .height = @intFromFloat(height),
            .target = .offscreen,
            .density = @intFromFloat(density),
            .display = runner.options.display,
            .paint_mode = runner.options.paint_mode,
        });
        runner.width = width;
        runner.height = height;
        runner.density = density;
        try runner.push(.{ .resize = .{ .width = width, .height = height } });
        try runner.settle();
    }

    // Output.

    fn dump(runner: *Runner, filter: []const u8, colors: bool) !void {
        const screen = runner.screen;
        const boxes = screen.texts.items(.box);
        const roles = screen.texts.items(.role);
        const icons = screen.texts.items(.icon);
        const file_icons = screen.texts.items(.file_icon);
        const colors_of = screen.texts.items(.color);
        for (screen.order.items) |index| {
            const drawn = screen.text_of(index);
            const icon = icons[index];
            if (filter.len > 0 and std.mem.find(u8, drawn, filter) == null) continue;
            const box = boxes[index];
            try runner.out.print("{d:.0} {d:.0} {d:.0} {d:.0} {t} ", .{
                box.x,
                box.y,
                box.width,
                box.height,
                roles[index],
            });
            try dump_text_label(runner.out, drawn, icon, file_icons[index]);
            if (colors) {
                const color = colors_of[index];
                try runner.out.print(" #{x:0>2}{x:0>2}{x:0>2}", .{ color.r, color.g, color.b });
            }
            try runner.out.writeByte('\n');
        }
    }

    /// Compares the frame with each watched place and prints each change of it.
    fn check_places(runner: *Runner) !void {
        for (&runner.places) |*slot| {
            const place = if (slot.*) |*value| value else continue;
            const spot = WatchedPlace.Spot.of(runner.screen, runner.text(place.needle)) orelse {
                place.drawn = false;
                continue;
            };
            if (!place.drawn) place.returns += 1;
            const shown = place.drawn and spot.same(&place.last, 0);
            place.drawn = true;
            place.last = spot;
            const same = spot.same(&place.start, place.tolerance);
            if (!same) place.moved = true;
            if (!shown) try runner.out.print(
                "place {s}: \"{s}\" at y {d:.1}, kept \"{s}\" at y {d:.1}\n",
                .{
                    if (same) "same" else "MOVED",
                    spot.text[0..spot.len],
                    spot.y,
                    place.start.text[0..place.start.len],
                    place.start.y,
                },
            );
        }
    }

    fn place_watch(runner: *Runner, needle: headless.Span, tolerance: f32) !void {
        const spot = WatchedPlace.Spot.of(runner.screen, runner.text(needle)) orelse
            return runner.fail_not_drawn(.{ .text = needle }, 1);
        for (&runner.places) |*slot| {
            if (slot.* != null) continue;
            slot.* = .{
                .needle = needle,
                .tolerance = tolerance,
                .start = spot,
                .last = spot,
            };
            return;
        }
        return runner.fail("too many watched places");
    }

    fn place_end(runner: *Runner, needle: headless.Span) !void {
        for (&runner.places) |*slot| {
            const place = if (slot.*) |*value| value else continue;
            if (!std.mem.eql(u8, runner.text(place.needle), runner.text(needle))) continue;
            const ended = place.*;
            slot.* = null;
            if (ended.moved) return runner.fail("a frame drew another place");
            if (ended.returns == 0) return runner.fail("no frame drew the place again");
            if (!ended.drawn) return runner.fail("the last frame does not draw the place");
            return;
        }
        return runner.fail("the place is not watched");
    }

    /// Sample the captured RGBA surface, in the same logical coordinates as `shot`.
    fn expect_fill(runner: *Runner, at: headless.Point, want: headless.Rgb) !void {
        if (at.x < 0 or at.y < 0 or at.x >= runner.width or at.y >= runner.height)
            return runner.fail("expect-fill: point outside the frame");
        var image = try runner.screen.inner.capture(runner.gpa);
        defer image.deinit(runner.gpa);
        const x: u32 = @intFromFloat(@floor(at.x * runner.density));
        const y: u32 = @intFromFloat(@floor(at.y * runner.density));
        if (x >= image.width or y >= image.height)
            return runner.fail("expect-fill: point outside the captured image");
        const rgb = image.pixel(x, y);
        if (rgb[0] != want.r or rgb[1] != want.g or rgb[2] != want.b)
            return runner.fail(try runner.scratch().print(
                "pixel ({d},{d}) #{x:0>2}{x:0>2}{x:0>2}, want #{x:0>2}{x:0>2}{x:0>2}",
                .{ x, y, rgb[0], rgb[1], rgb[2], want.r, want.g, want.b },
            ));
    }

    fn shot(runner: *Runner, path: []const u8, area: ?headless.Rect, scale: f32) !void {
        var image = try runner.screen.inner.capture(runner.gpa);
        defer image.deinit(runner.gpa);
        const density = runner.density;
        const full: headless.Rect = .{
            .x = 0,
            .y = 0,
            .width = runner.width,
            .height = runner.height,
        };
        const rect = area orelse full;
        const x0: u32 = @intFromFloat(@max(rect.x * density, 0));
        const y0: u32 = @intFromFloat(@max(rect.y * density, 0));
        const right: u32 = @intFromFloat(@max((rect.x + rect.width) * density, 0));
        const x1: u32 = @min(image.width, right);
        const bottom: u32 = @intFromFloat(@max((rect.y + rect.height) * density, 0));
        const y1: u32 = @min(image.height, bottom);
        if (x1 <= x0 or y1 <= y0) return runner.fail("shot: the area is outside the frame");
        const width_in: f32 = @floatFromInt(x1 - x0);
        const height_in: f32 = @floatFromInt(y1 - y0);
        const width_out: u32 = @max(1, @as(u32, @intFromFloat(@round(width_in * scale))));
        const height_out: u32 = @max(1, @as(u32, @intFromFloat(@round(height_in * scale))));
        if (width_out > gui.png.SIDE_MAX or height_out > gui.png.SIDE_MAX) {
            return runner.fail("shot: too large");
        }
        var cropped: gui.png.Image = try .init(runner.gpa, width_out, height_out);
        defer cropped.deinit(runner.gpa);
        // The nearest source pixel of each pixel.
        for (0..height_out) |row| {
            const row_in: u32 = @intFromFloat(@as(f32, @floatFromInt(row)) / scale);
            const source_row: u32 = y0 + @min(y1 - y0 - 1, row_in);
            for (0..width_out) |column| {
                const column_in: u32 = @intFromFloat(@as(f32, @floatFromInt(column)) / scale);
                const source_column: u32 = x0 + @min(x1 - x0 - 1, column_in);
                const from = (@as(usize, source_row) * image.width + source_column) * 4;
                const to = (row * width_out + column) * 4;
                @memcpy(cropped.pixels[to..][0..4], image.pixels[from..][0..4]);
            }
        }
        if (std.fs.path.dirname(path)) |dir| {
            std.Io.Dir.cwd().createDirPath(runner.io, dir) catch |err|
                return runner.fail(try runner.scratch().print("shot: {s}: {t}", .{ dir, err }));
        }
        const file = std.Io.Dir.cwd().createFile(runner.io, path, .{}) catch |err|
            return runner.fail(try runner.scratch().print("shot: {s}: {t}", .{ path, err }));
        defer file.close(runner.io);
        var buffer: [64 << 10]u8 = undefined;
        var file_writer = file.writer(runner.io, &buffer);
        try gui.png.encode(runner.gpa, cropped, &file_writer.interface);
        try file_writer.interface.flush();
    }

    // Checks on two texts.

    fn pair_boxes(runner: *Runner, pair: headless.Pair) Failure![2]Rect {
        return .{
            try runner.box_of(pair.first, pair.first_nth),
            try runner.box_of(pair.second, pair.second_nth),
        };
    }

    fn exec(runner: *Runner, command: headless.Command) !void {
        switch (command) {
            .echo => |span| try runner.out.print("{s}\n", .{runner.text(span)}),
            .quit => runner.quit = true,
            .settle => try runner.settle(),
            .size => |size| {
                const width = size.width orelse runner.width;
                try runner.resize(width, size.height orelse runner.height, runner.density);
            },
            .density => |density| try runner.resize(runner.width, runner.height, density),
            .wait_text => |item| {
                const drawn: Until = .{ .drawn = .{ .target = item.target, .count = item.count } };
                if (!try runner.wait_until(drawn, item.timeout_ms)) {
                    _ = try runner.box_of(item.target, item.count);
                }
            },
            .wait_ms => |ms| _ = try runner.wait_until(.time, ms),
            .wait_session => |item| {
                const suffix = runner.text(item.session);
                if (!try runner.wait_until(.{ .session = suffix }, item.timeout_ms)) {
                    return runner.fail(try runner.scratch().print(
                        "the open session is not {s} after {d} ms",
                        .{ suffix, item.timeout_ms },
                    ));
                }
            },
            .wait_gone => |item| {
                if (!try runner.wait_until(.{ .gone = item.target }, item.timeout_ms)) {
                    return runner.fail(try runner.scratch().print(
                        "still drawn after {d} ms",
                        .{item.timeout_ms},
                    ));
                }
            },
            .expect => |item| {
                const least = item.count orelse 1;
                if (runner.count(item.target) < least) _ = try runner.box_of(item.target, least);
            },
            .expect_not => |item| {
                const total = runner.count(item.target);
                if (item.count) |limit| {
                    if (total >= limit) return runner.fail(try runner.scratch().print(
                        "drawn {d} times, want fewer than {d}",
                        .{ total, limit },
                    ));
                } else if (total > 0) return runner.fail(try runner.scratch().print(
                    "drawn {d} times, want none",
                    .{total},
                ));
            },
            .expect_order => |range| {
                var last_x: ?f32 = null;
                const targets = runner.script.targets.items[range.start..][0..range.len];
                for (targets, 0..) |target, index| {
                    const box = try runner.box_of(target, 1);
                    if (last_x) |x| {
                        if (box.x <= x) return runner.fail(try runner.scratch().print(
                            "item {d} is not right of the one before ({d} <= {d})",
                            .{ index + 1, box.x, x },
                        ));
                    }
                    last_x = box.x;
                }
            },
            .expect_indent => |pair| {
                const boxes = try runner.pair_boxes(pair);
                const indent = boxes[1].x - boxes[0].x;
                if (indent <= 0 or indent < pair.limit) {
                    const format = "indent {d}, want at least {d}";
                    return runner.fail(try runner.scratch().print(format, .{ indent, pair.limit }));
                }
            },
            .expect_x => |pair| {
                const boxes = try runner.pair_boxes(pair);
                const delta = @abs(boxes[1].x - boxes[0].x);
                if (delta > pair.limit) return runner.fail(try runner.scratch().print(
                    "x differs by {d} (tolerance {d})",
                    .{ delta, pair.limit },
                ));
            },
            .expect_y => |pair| {
                const boxes = try runner.pair_boxes(pair);
                const delta = @abs(boxes[1].center().y - boxes[0].center().y);
                if (delta > pair.limit) return runner.fail(try runner.scratch().print(
                    "y differs by {d} (tolerance {d})",
                    .{ delta, pair.limit },
                ));
            },
            .expect_gap => |pair| {
                const boxes = try runner.pair_boxes(pair);
                const gap = boxes[1].y - (boxes[0].y + boxes[0].height);
                if (boxes[1].y <= boxes[0].y) {
                    return runner.fail("the second is not below the first");
                }
                if (gap > pair.limit) return runner.fail(try runner.scratch().print(
                    "gap {d}, want at most {d}",
                    .{ gap, pair.limit },
                ));
            },
            .expect_clip => |target| {
                const clip = runner.screen.clipboard.items;
                const ok = switch (target) {
                    .text => |span| std.mem.find(u8, clip, runner.text(span)) != null,
                    .exact => |span| std.mem.eql(u8, clip, runner.text(span)),
                    .icon, .role, .point => false,
                };
                if (!ok) return runner.fail(try runner.scratch().print(
                    "the clipboard is {f}",
                    .{std.json.fmt(clip, .{})},
                ));
            },
            .expect_not_clip => |span| {
                if (std.mem.find(u8, runner.screen.clipboard.items, runner.text(span)) != null) {
                    return runner.fail("the clipboard has it");
                }
            },
            .expect_fill => |item| try runner.expect_fill(item.at, item.color),
            .expect_color => |item| {
                const index = runner.find(item.target, item.nth) orelse {
                    _ = try runner.box_of(item.target, item.nth);
                    unreachable;
                };
                const color = runner.screen.texts.items(.color)[index];
                const want = item.color;
                if (color.r != want.r or color.g != want.g or color.b != want.b) {
                    return runner.fail(try runner.scratch().print(
                        "color #{x:0>2}{x:0>2}{x:0>2}, want #{x:0>2}{x:0>2}{x:0>2}",
                        .{ color.r, color.g, color.b, want.r, want.g, want.b },
                    ));
                }
            },
            .shot => |item| try runner.shot(runner.text(item.path), item.area, item.scale),
            .dump => |item| try runner.dump(runner.text(item.filter), item.colors),
            .pointer => |item| try runner.pointer(item.action, item.at, item.mods),
            .wheel => |item| {
                const position = try runner.point_of(item.at);
                const mods = modifiers_of(runner.held);
                // A script's dy > 0 scrolls toward the start; ymui's y > 0 scrolls down.
                // reference: src/gui/app_headless.odin:1009 (dx keeps its sign)
                const scroll: ymui.sim.InputOp.Scroll = .{
                    .position = position,
                    .dx = item.dx,
                    .dy = -item.dy,
                    .mods = mods,
                };
                try runner.emit(.{ .scroll = scroll });
                try runner.settle();
            },
            .drag => |item| try runner.drag(item.from, item.to),
            .key => |item| {
                // ymui has no key releases: `key-up` only ends a held key.
                if (!item.up) try runner.keys(item.keys);
            },
            .hold => |mods| runner.held = mods,
            .type => |span| try runner.type_text(runner.text(span)),
            .ime => |item| try runner.ime_preedit(runner.text(item.text), item.cursor),
            .ime_commit => |span| {
                const committed = runner.text(span);
                if (!std.unicode.utf8ValidateSlice(committed)) {
                    return runner.fail("ime-commit: not UTF-8");
                }
                try runner.emit(.{ .ime_commit = committed });
                try runner.settle();
            },
            .ime_cancel => {
                try runner.emit(.ime_cancel);
                try runner.settle();
            },
            .expect_ime => |target| try runner.expect_ime(target),
            .paste => |item| {
                if (!item.from_file) return runner.paste(runner.text(item.text));
                const path = runner.text(item.text);
                const limit: std.Io.Limit = .limited(PASTE_FILE_BYTES_MAX);
                const file = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.join(runner.scratch(), &.{ runner.project_root, path });
                const bytes = std.Io.Dir.cwd().readFileAlloc(
                    runner.io,
                    file,
                    runner.gpa,
                    limit,
                ) catch |err|
                    return runner.fail(try runner.scratch().print(
                        "paste file {s}: {t}",
                        .{ path, err },
                    ));
                defer runner.gpa.free(bytes);
                try runner.paste(bytes);
            },
            .agent => |item| {
                const index = try runner.agent_session("agent", item.session);
                try runner.agent_event(index, item.event);
                try runner.settle();
            },
            .agent_bg => |item| {
                // Any session of the scripted link, also one off screen.
                const part = runner.text(item.session);
                if (runner.real != null) {
                    return runner.fail("agent-bg: the real host runs the agent");
                }
                if (std.mem.eql(u8, part, "fork") and runner.oracle_owner_len > 0) {
                    const owner_id = runner.oracle_owner[0..runner.oracle_owner_len];
                    if (runner.app.find_session(owner_id)) |idx| {
                        const entry = &runner.app.sessions.items[idx];
                        switch (runner.script.events.get(item.event)) {
                            .agent_start => entry.oracle_status = .running,
                            .ui_request => entry.oracle_status = .waiting,
                            .agent_end, .agent_settled => {
                                if (entry.oracle_status == .running) entry.oracle_status = .idle;
                            },
                            else => {},
                        }
                    }
                    try runner.settle();
                    return;
                }
                const index = runner.scripted_holding(part) orelse return runner.fail(
                    try runner.scratch().print("agent-bg {s}: no session matches", .{part}),
                );
                try runner.agent_event(index, item.event);
                try runner.settle();
            },
            .agent_oracle => |item| {
                if (runner.real != null) {
                    return runner.fail("agent-oracle: the real host runs the agent");
                }
                const part = runner.text(item.session);
                const owner_idx: ?u32 = if (part.len > 0) idx: {
                    if (runner.app.find_session(part)) |found| break :idx found;
                    for (0..runner.app.session_count()) |i| {
                        if (std.mem.find(u8, runner.app.session_id(@intCast(i)), part) != null) {
                            break :idx @intCast(i);
                        }
                    }
                    break :idx null;
                } else if (runner.app.current()) |cur|
                    runner.app.find_session(cur)
                else
                    null;
                const idx = owner_idx orelse return runner.fail(
                    try runner.scratch().print("agent-oracle {s}: no session matches", .{part}),
                );
                const owner_id = runner.app.session_id(idx);
                const keep = @min(owner_id.len, runner.oracle_owner.len);
                @memcpy(runner.oracle_owner[0..keep], owner_id[0..keep]);
                runner.oracle_owner_len = @intCast(keep);
                const entry = &runner.app.sessions.items[idx];
                entry.has_oracle = true;
                entry.set_oracle(runner.text(item.title), runner.text(item.description));
                try runner.settle();
            },
            .oracle_ready => {
                if (runner.oracle_owner_len == 0) {
                    return runner.fail("oracle-ready: no oracle");
                }
                try runner.settle();
            },
            .agent_file => |range| {
                const open = try runner.agent_session("agent-file", .empty);
                for (range.start..range.start + range.len) |index| {
                    try runner.agent_event(open, @intCast(index));
                }
                try runner.settle();
            },
            .agent_fail => |item| runner.fails.set(item.command, item.message),
            .diff_fail => |message| runner.diff_fail = message,
            .agent_exit => |item| {
                const open = try runner.agent_session("agent-exit", item.session);
                try runner.start_session(open);
                const arena = runner.arena_state.allocator();
                var lines: Writer.Allocating = .init(arena);
                const id = try arena.dupe(u8, runner.scripted_id(open));
                const translator = &runner.scripted.items(.translator)[open];
                const stderr = runner.text(item.stderr);
                try translator.exit(id, &runner.script.events, item.code, stderr, &lines.writer);
                try runner.deliver(open, lines.written());
                try runner.settle();
            },
            .agent_start => {
                // The open session starts as at a first prompt, without one; on the real host
                // the launch made it. Then its runner: the sidebar lists it.
                if (runner.real == null) {
                    if (runner.scripted_current()) |open| {
                        try runner.start_session(open);
                    } else {
                        try runner.new_session();
                    }
                }
                if (!try runner.wait_until(.listed, headless.WAIT_MS)) {
                    return runner.fail(std.fmt.comptimePrint(
                        "agent-start: no session started in {d} ms",
                        .{headless.WAIT_MS},
                    ));
                }
            },
            .agent_expect => |item| {
                if (!try runner.wait_until(.{ .sent = item.command }, item.timeout_ms)) {
                    const format = "the app sent no {t} in {d} ms";
                    return runner.fail(try runner.scratch().print(
                        format,
                        .{ item.command, item.timeout_ms },
                    ));
                }
                const index = runner.first_sent(item.command).?;
                runner.sent.items(.consumed)[index] = true;
                const line = runner.sent_text(index);
                try runner.out.print("agent-expect {s}\n", .{line});
                if (item.has.len > 0) {
                    const has = runner.text(item.has);
                    const ok = switch (item.match) {
                        .contains => std.mem.find(u8, line, has) != null or
                            try contains_json_escaped(runner.scratch(), line, has),
                        .equal => std.mem.eql(u8, line, has),
                    };
                    if (!ok) {
                        const format = "{t} has no {s}{s}: {s}";
                        const mode = switch (item.match) {
                            .contains => "",
                            .equal => " as the whole line",
                        };
                        return runner.fail(try runner.scratch().print(
                            format,
                            .{ item.command, has, mode, line },
                        ));
                    }
                }
            },
            .agent_expect_not => |unwanted| {
                if (runner.first_sent(unwanted)) |index| {
                    return runner.fail(try runner.scratch().print(
                        "the app sent {s}",
                        .{runner.sent_text(index)},
                    ));
                }
            },
            .idle => |ms| {
                if (!try runner.wait_until(.idle, ms)) {
                    const format = "a turn still runs after {d} ms";
                    return runner.fail(try runner.scratch().print(format, .{ms}));
                }
            },
            .client_state => {
                const current = runner.app.current() orelse "";
                const status = runner.app.timeline.turn_status;
                const word = if (status) |value| @tagName(value) else "none";
                try runner.out.print("session {s} turn {s}\n", .{ current, word });
            },
            .place_watch => |item| try runner.place_watch(item.needle, item.tolerance),
            .place_end => |needle| try runner.place_end(needle),
            .refuse_items => |reads| {
                if (runner.items_refusals > 0) return runner.fail(
                    try runner.scratch().print("{d} reads not refused", .{runner.items_refusals}),
                );
                runner.items_refusals = reads;
            },
            .expect_alerts => |want| if (runner.alerts != want) return runner.fail(
                try runner.scratch().print("{d} alerts, want {d}", .{ runner.alerts, want }),
            ),
            .agent_sent => {
                for (0..runner.sent.len) |index| {
                    try runner.out.print("{s}\n", .{runner.sent_text(@intCast(index))});
                }
            },
            .clip => try runner.out.print("{s}\n", .{runner.screen.clipboard.items}),
            .advance => |ms| {
                runner.screen.advance(ms);
                if (runner.usage_host) |*host| {
                    host.clock.unix_ms += ms;
                    host.clock.elapsed_ms += ms;
                }
                try runner.settle();
            },
            .disk_free => |gib| {
                runner.app.status.disk_free_fixed = @as(u64, gib) << 30;
                runner.app.status.disk_check_at_ms = 0;
                try runner.settle();
            },
            .usage_host => |host| {
                try runner.start_usage(host.unix_ms, runner.text(host.methods));
                try runner.settle();
            },
            .usage_reply => |span| try runner.reply_usage(runner.text(span)),
            .profile_reply => |span| try runner.open_profile(runner.text(span)),
            .expect_usage_meter => |meter| try runner.expect_usage_meter(meter.used, meter.tick),
            .fake_model => |model| try runner.fake_model(model.provider, model.model),
            .folder => |chosen| {
                if (!runner.app.take_folder_picker()) return runner.fail("no folder chooser");
                if (chosen) |span| {
                    const real = runner.real orelse return runner.fail("no real host");
                    const path = runner.text(span);
                    if (real.open_folder(runner.app, runner.scratch(), path)) {
                        runner.project_root = runner.app.project_root();
                        const mode = runner.github.mode;
                        runner.github.deinit();
                        runner.github = .{
                            .mode = mode,
                            .origin = .{ .project = runner.project_root },
                        };
                        runner.app.pulls.deinit();
                        runner.app.pulls = .{ .project = true };
                    }
                }
                try runner.settle();
            },
            .drop => |range| {
                const spans = runner.script.spans.items[range.start..][0..range.len];
                const center = try ymui.testing.Testing.center_of(runner.ctx, "prompt");
                for (spans) |span| {
                    const source = runner.text(span);
                    const prefix = "testdata/headless/";
                    const file = if (std.mem.startsWith(u8, source, prefix)) fixture: {
                        const folder = std.fs.path.dirname(runner.options.script) orelse ".";
                        const relative = source[prefix.len..];
                        break :fixture try std.fs.path.join(runner.scratch(), &.{ folder, relative });
                    } else source;
                    const path = try runner.screen.input.events.append_text(runner.gpa, file);
                    try runner.push(.{ .drop = .{ .path = path, .position = center } });
                }
                try runner.settle();
            },
            .expect_notdef => |most| {
                const boxes = runner.screen.inner.notdef_drawn;
                runner.screen.inner.notdef_drawn = 0;
                if (boxes > most) {
                    const format = "{d} missing-glyph boxes drawn (at most {d})";
                    return runner.fail(try runner.scratch().print(format, .{ boxes, most }));
                }
            },
            .host_build => |span| try runner.set_own_build(runner.text(span)),
            .window => |action| {
                switch (action) {
                    .blur => try runner.push(.focus_lost),
                    .focus => try runner.push(.focus_gained),
                    .hide => runner.screen.hidden = true,
                    .show => runner.screen.hidden = false,
                    // The GUI has no quit dialog: a close ends the app, as `quit`.
                    .close => {
                        runner.quit = true;
                        return;
                    },
                }
                try runner.settle();
            },
            .mic => |words| runner.mic_result = words,
            .audit_frame => try runner.audit_frame(),
            .audit_hover_sweep => |max_targets| try runner.audit_hover_sweep(max_targets),
            .audit_matrix => |max_targets| try runner.audit_matrix(max_targets),
            .expect_layout => |scope| switch (scope) {
                .frame => if (try runner.lint_frame() > 0) return runner.fail("layout faults"),
                .sizes => try runner.expect_layout_sizes(),
            },
            .expect_focus => |target| {
                if (!(try runner.node_of(target, 1)).focused) return runner.fail(
                    try runner.scratch().print("the focus is at {s}", .{runner.focused_name()}),
                );
            },
            .expect_value => |item| {
                const node = try runner.node_of(item.target, 1);
                if (!std.mem.eql(u8, node.value, runner.text(item.value))) return runner.fail(
                    try runner.scratch().print("the value is \"{s}\"", .{node.value}),
                );
            },
            .expect_tab_walk => |stops_min| try runner.expect_tab_walk(stops_min),
            .dump_roles => |filter| try runner.dump_roles(runner.text(filter)),
            .unsupported => |word| {
                if (word == .@"host-wire" and runner.real == null) {
                    runner.simulated_host_wire = true;
                    runner.host_stale_active = true;
                    return;
                }
                return runner.fail(try runner.scratch().print(
                    "{t}: this GUI has no such command",
                    .{word},
                ));
            },
        }
    }
};

/// Connects to the host of `folder` (private ephemeral host by default, or shared daemon when
/// `YMIR_HOST_MODE=shared`) and returns its project id (plus any owned ephemeral host handle).
fn connect_real(
    client: *Client,
    io: std.Io,
    arena: Allocator,
    environ_map: *const std.process.Environ.Map,
    folder: []const u8,
    project_buffer: *[PROJECT_ID_BYTES_MAX]u8,
    build_buffer: *[BUILD_ID_BYTES_MAX]u8,
    build_len: *u8,
    owned_host: *?discover.Host,
) !link.Project {
    var folder_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const folder_len = try std.Io.Dir.cwd().realPathFile(io, folder, &folder_buffer);
    const project_folder = folder_buffer[0..folder_len];
    var server_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const server_path = try discover.server_next_to_self(io, &server_buffer);
    switch (discover.host_mode_from_env(environ_map)) {
        .ephemeral => {
            owned_host.* = try discover.start_ephemeral_host(client, io, .{
                .server_path = server_path,
                .args = &.{ "--project", project_folder },
                .environ_map = environ_map,
            });
        },
        .shared => {
            var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
            const socket_path = try discover.default_socket_path(&socket_buffer, environ_map);
            _ = try discover.connect_or_start(client, io, socket_path, .{
                .server_path = server_path,
                .args = &.{ "--exit-when-empty", "--project", project_folder },
                .environ_map = environ_map,
            });
        },
    }
    const hello = try client.handshake(arena);
    const host = hello.host orelse return error.NotAHost;
    const build = hello.server_info.build;
    if (build.len > build_buffer.len) return error.NoSpaceLeft;
    @memcpy(build_buffer[0..build.len], build);
    build_len.* = @intCast(build.len);
    const project = discover.project_of(io, host.projects, project_folder) orelse
        return error.NoProject;
    if (project.id.len > project_buffer.len) return error.NoSpaceLeft;
    @memcpy(project_buffer[0..project.id.len], project.id);
    return .{ .id = project_buffer[0..project.id.len] };
}

fn modifiers_of(mods: headless.Mods) ymui.event.Modifiers {
    return .{ .shift = mods.shift, .alt = mods.alt, .ctrl = mods.ctrl, .super = mods.cmd };
}

fn key_code(key: headless.Key) ymui.event.KeyCode {
    return switch (key) {
        .enter => .enter,
        .escape => .escape,
        .tab => .tab,
        .backspace => .backspace,
        .delete => .delete,
        .up => .up,
        .down => .down,
        .left => .left,
        .right => .right,
        .home => .home,
        .end => .end,
        .f1 => .f1,
        .f2 => .f2,
        .f5 => .f5,
        .f6 => .f6,
        .char => .codepoint,
    };
}

/// Read a snapshot into this run only; the window never opens the source database.
fn load_gui_state(
    io: std.Io,
    persistence: *@import("state_store").Persistence,
    fixture_path: []const u8,
) !void {
    const store = @import("state_store");
    const parent = std.fs.path.dirname(fixture_path) orelse ".";
    const dir = try std.Io.Dir.cwd().openDir(io, parent, .{});
    defer dir.close(io);
    const found = dir.statFile(io, "state.json", .{ .follow_symlinks = false }) catch |err|
        switch (err) {
            error.FileNotFound => return,
            else => |rest| return rest,
        };
    if (found.kind != .file) return error.InvalidState;
    const seed = try dir.openFile(io, "state.json", .{ .follow_symlinks = false });
    defer seed.close(io);
    const stat = try seed.stat(io);
    if (stat.kind != .file or stat.size > store.schema.MAX_BYTES) return error.InvalidState;
    const arena = persistence.arena.allocator();
    const bytes = try arena.alloc(u8, @intCast(stat.size + 1));
    const len = try seed.readPositionalAll(io, bytes, 0);
    if (len != stat.size) return error.InvalidState;
    persistence.state = try store.schema.decode(arena, bytes[0..len]);
}

/// Runs the script; the exit code: 0 passed, 1 a command failed (or the script does not parse).
pub fn run(
    gpa: Allocator,
    io: std.Io,
    out: *Writer,
    err_out: *Writer,
    options: Options,
) !u8 {
    var diagnostics: headless.Diagnostics = .{};
    var script = headless.parse_file(gpa, io, options.script, &diagnostics) catch |err| {
        try err_out.print("FAIL {s}:{d}: {s} {s} ({t})\n", .{
            options.script,
            diagnostics.line,
            diagnostics.message,
            diagnostics.subject_text(),
            err,
        });
        try err_out.flush();
        return 1;
    };
    defer script.deinit(gpa);

    var screen: Screen = .{
        .inner = undefined,
        .gpa = gpa,
        .clock = if (options.real)
            .real(options.real_clock_offset_ms)
        else
            .at_ms(VIRTUAL_CLOCK_START_MS),
    };
    try screen.inner.init(gpa, io, .{
        .title = "ymir headless",
        .width = headless.SIZE_WIDTH,
        .height = headless.SIZE_HEIGHT,
        .target = .offscreen,
        .density = headless.DENSITY,
        .paint_mode = options.paint_mode,
        .display = options.display,
    });
    defer screen.deinit();
    var context_options = options.display.context_options();
    const compare = options.environ_map.get("YMIR_VIEW_COMPARE") orelse "";
    context_options.view_compare = std.mem.eql(u8, compare, "1");
    const ctx = try ymui.Context.create(gpa, context_options);
    defer ctx.destroy(gpa);
    var app: App = .init(gpa);
    app.composer.image_io = io;
    app.view.chat_rich_blocks = options.display.chat_rich_blocks;
    app.view.rich_export_enabled = true;
    defer app.deinit();
    // The About page shows this path; with no path it shows "ymir".
    var exe_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(io, &exe_buffer) catch 0;
    const exe_home = options.environ_map.get("HOME") orelse "";
    app.settings_window.set_executable(exe_buffer[0..exe_len], exe_home);
    const ephemeral = !(options.real and options.environ_map.get("YMIR_STATE_DIR") != null);
    var persistence = try @import("state_store").Persistence.open(
        gpa,
        io,
        options.environ_map,
        ephemeral,
    );
    defer persistence.close(io);
    var storage_root_dir: ?std.Io.Dir = null;
    defer if (storage_root_dir) |d| d.close(io);
    if (!options.real and std.mem.eql(u8, std.fs.path.basename(options.script), "storage.txt")) {
        if (persistence.directory()) |dir| {
            if (dir.createDirPathOpen(io, "storage_test_root", .{})) |root_dir| {
                storage_root_dir = root_dir;
                const sessions_dir = root_dir.createDirPathOpen(io, "sessions", .{}) catch null;
                if (sessions_dir) |sd| {
                    defer sd.close(io);
                    const session_data: [2000]u8 = @splat('a');
                    sd.writeFile(io, .{ .sub_path = "chat.jsonl", .data = &session_data }) catch {};
                }
                const pastes_dir = root_dir.createDirPathOpen(io, "pastes", .{}) catch null;
                if (pastes_dir) |pd| {
                    defer pd.close(io);
                    const paste_data: [800]u8 = @splat('b');
                    pd.writeFile(io, .{ .sub_path = "old.txt", .data = &paste_data }) catch {};
                    const now = std.Io.Timestamp.now(io, .real);
                    const two_days: std.Io.Timestamp = .{
                        .nanoseconds = now.nanoseconds - 2 * std.time.ns_per_day,
                    };
                    pd.setTimestamps(io, "old.txt", .{
                        .modify_timestamp = .{ .new = two_days },
                    }) catch {};
                }
            } else |_| {}
        }
    }
    const script_source = std.Io.Dir.cwd().readFileAlloc(
        io,
        options.script,
        gpa,
        .limited(headless.SCRIPT_BYTES_MAX),
    ) catch "";
    defer if (script_source.len > 0) gpa.free(script_source);
    var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const project_len = try std.Io.Dir.cwd().realPathFile(io, options.folder, &path_buffer);
    const project_root = path_buffer[0..project_len];
    app.pulls.project = true;
    app.terminals.available = @import("TerminalRuntime.zig").supported;
    app.set_project_root(project_root);
    app.set_project(std.fs.path.basename(project_root));
    app.status.disk_free_fixed = first_disk_free(&script, options.real);
    if (!options.real) {
        if (options.fixture) |path| try load_gui_state(io, &persistence, path);
    }
    const home = options.environ_map.get("HOME");
    app.install_skills.available = home != null;
    try app.window_themes.start(gpa, io, home);
    try persistence.restore(&app, project_root);
    try persistence.restore_subagents(io, &app);
    // The window starts with the keys in the prompt.
    app.focus = .composer;
    app.palette.skill_rows = false;
    var runner: Runner = .{
        .gpa = gpa,
        .io = io,
        .out = out,
        .err_out = err_out,
        .script = &script,
        .screen = &screen,
        .ctx = ctx,
        .app = &app,
        .arena_state = .init(gpa),
        .frame_arena = .init(gpa),
        .options = options,
        .state_dir = storage_root_dir orelse persistence.directory(),
        .project_root = project_root,
        .script_source = script_source,
        .github = .{
            .mode = .{ .fixtures = if (options.environ_map.get("YMIR_GITHUB_FAKE")) |folder|
                .{ .folder = folder }
            else
                .missing },
            .origin = .{ .project = project_root },
        },
    };
    defer runner.github.deinit();
    defer runner.deinit();
    var real_connection: HostConnection = undefined;
    defer if (runner.real) |real| real.deinit();
    var client: Client = undefined;
    var client_live = false;
    defer if (client_live) client.deinit();
    var project_buffer: [PROJECT_ID_BYTES_MAX]u8 = undefined;
    var files_owned_host: ?discover.Host = null;
    defer if (files_owned_host) |*owned| {
        if (client_live) client.close();
        _ = owned.stop(io) catch |err| {
            std.log.debug("headless ephemeral host stop failed: {t}", .{err});
        };
    };
    var files_session: [ymir_client.client.SESSION_ID_BYTES_MAX]u8 = undefined;
    if (options.fixture) |path| {
        if (options.real) {
            try err_out.print("FAIL {s}: a fixture is for the scripted link\n", .{options.script});
            try err_out.flush();
            return 1;
        }
        runner.load_host(path, options.backends) catch |err| switch (err) {
            error.Failed => {
                const message = runner.message[0..runner.message_len];
                try err_out.print("FAIL {s}: {s}\n", .{ options.script, message });
                try err_out.flush();
                return 1;
            },
            else => |other| return other,
        };
    }
    const fixture_files = options.fixture != null and
        options.environ_map.get("YMIR_HEADLESS_FILES") != null;
    if (options.real) {
        const root = @import("state_store").state_root(
            persistence.arena.allocator(),
            io,
            options.environ_map,
        ) catch |err| root: {
            std.log.warn("No host state folder: {t}", .{err});
            break :root null;
        };
        const host_mode = discover.host_mode_from_env(options.environ_map);
        real_connection = try .init_with_mode(
            gpa,
            io,
            if (host_mode == .shared) .shared_host else .ephemeral_host,
            root,
            project_root,
            options.startup,
        );
        runner.real = &real_connection;
    } else {
        if (fixture_files) {
            client = try .init(gpa, io, .{ .name = "ymir" });
            client_live = true;
            const arena = runner.arena_state.allocator();
            var build: [BUILD_ID_BYTES_MAX]u8 = undefined;
            var build_len: u8 = 0;
            const project = try connect_real(
                &client,
                io,
                arena,
                options.environ_map,
                project_root,
                &project_buffer,
                &build,
                &build_len,
                &files_owned_host,
            );
            // The fixture's chat is scripted, but its project files use a private host.
            const created = try client.call(arena, .@"session/create", .{ .project = project.id });
            const id = created.session.id;
            if (id.len > files_session.len) return error.NoSpaceLeft;
            @memcpy(files_session[0..id.len], id);
            runner.files_host = .{ .client = &client, .session = files_session[0..id.len] };
        }
        if (options.startup.requested(&app)) |id| {
            const index = runner.scripted_find(id) orelse try runner.scripted_add(id, true);
            try runner.open_session(index, .existing);
        } else if (options.startup != .continue_last) {
            const index = try runner.scripted_add(SESSION_PREFIX ++ "1", false);
            runner.launch = index;
            try runner.open_session(index, .created);
        }
    }
    try runner.settle();
    if (options.real) try runner.wait_for_initial_host();
    const commands = script.entries.items(.command);
    const lines = script.entries.items(.line);
    for (commands, lines) |command, line| {
        runner.current_line = line;
        runner.exec(command) catch |err| switch (err) {
            error.Failed => {
                try out.flush();
                if (context_options.view_compare) try report_views(out, ctx.views.total);
                const message = runner.message[0..runner.message_len];
                try err_out.print("FAIL {s}:{d}: {s}\n", .{ options.script, line, message });
                try err_out.flush();
                return 1;
            },
            else => |other| return other,
        };
        try out.flush();
        if (runner.quit) break;
    }
    persistence.save_on_exit(io, gpa, &app, runner.project_root);
    if (context_options.view_compare) {
        try report_views(out, ctx.views.total);
        if (ctx.views.total.mismatches != 0) return 1;
    }
    return 0;
}

fn script_line_timestamp(source: []const u8, line_no: u32) ?i64 {
    if (line_no == 0 or source.len == 0) return null;
    var rest = std.mem.splitScalar(u8, source, '\n');
    var n: u32 = 0;
    while (rest.next()) |line| {
        n += 1;
        if (n != line_no) continue;
        const key = "\"timestamp\"";
        const key_pos = std.mem.find(u8, line, key) orelse return null;
        var pos = key_pos + key.len;
        while (pos < line.len and (line[pos] == ' ' or line[pos] == '\t' or line[pos] == ':')) : (pos += 1) {}
        const start = pos;
        while (pos < line.len and line[pos] >= '0' and line[pos] <= '9') : (pos += 1) {}
        if (pos == start) return null;
        const ts_ms = std.fmt.parseInt(i64, line[start..pos], 10) catch return null;
        return @divFloor(ts_ms, 1000);
    }
    return null;
}

fn inject_item_at(arena: Allocator, lines: []const u8, epoch_s: i64) Allocator.Error![]const u8 {
    if (epoch_s < 0) return lines;
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(epoch_s) };
    const day_secs = es.getDaySeconds();
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    var at_buf: [32]u8 = undefined;
    const at_field = std.fmt.bufPrint(&at_buf, ",\"at\":\"{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\"", .{
        yd.year,
        md.month.numeric(),
        @as(u8, md.day_index) + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch unreachable;
    const needle = ",\"status\":\"";
    var out: std.ArrayList(u8) = .empty;
    var rest = lines;
    while (std.mem.find(u8, rest, needle)) |pos| {
        try out.appendSlice(arena, rest[0..pos]);
        try out.appendSlice(arena, at_field);
        try out.appendSlice(arena, needle);
        rest = rest[pos + needle.len ..];
    }
    if (out.items.len == 0) return lines;
    try out.appendSlice(arena, rest);
    return out.items;
}

fn contains_json_escaped(
    arena: Allocator,
    line: []const u8,
    needle: []const u8,
) Allocator.Error!bool {
    const quoted = std.json.Stringify.valueAlloc(arena, needle, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (quoted.len < 2) return false;
    return std.mem.find(u8, line, quoted[1 .. quoted.len - 1]) != null;
}

fn report_views(out: *Writer, counts: ymui.view.Counts) Writer.Error!void {
    try out.print("views: {d} builds, {d} replays, {d} compares, {d} mismatches\n", .{
        counts.builds, counts.replays, counts.compares, counts.mismatches,
    });
    try out.flush();
}

test "headless run: contains_json_escaped matches decoded prompt text inside JSON wire line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const wire_line = "{\"type\":\"prompt\",\"message\":\"<diff-ref file=\\\"src/main.txt\\\" " ++
        "lines=\\\"3-7\\\">\\n line 3 of main\\n</diff-ref>\"}";
    try std.testing.expect(try contains_json_escaped(
        arena.allocator(),
        wire_line,
        "<diff-ref file=\"src/main.txt\" lines=\"3-7\">\n line 3 of main",
    ));
    try std.testing.expect(!try contains_json_escaped(
        arena.allocator(),
        wire_line,
        "<diff-ref file=\"src/other.txt\" lines=\"3-7\">\n line 3 of main",
    ));
}

const SleepProbe = struct {
    threadlocal var calls: u32 = 0;

    fn sleep(p: ?*anyopaque, timeout: std.Io.Timeout) std.Io.Cancelable!void {
        calls += 1;
        return std.testing.io.vtable.sleep(p, timeout);
    }

    fn init(vtable: *std.Io.VTable) std.Io {
        calls = 0;
        vtable.* = std.testing.io.vtable.*;
        vtable.sleep = sleep;
        return .{ .userdata = std.testing.io.userdata, .vtable = vtable };
    }
};

test "headless run: scripted wait 2000 advances clock without real sleep" {
    const gpa = std.testing.allocator;
    var vtable: std.Io.VTable = undefined;
    const io = SleepProbe.init(&vtable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const project_root = root_buf[0..root_len];
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("HOME", project_root);

    var diagnostics: headless.Diagnostics = .{};
    var script = try headless.parse(gpa, io, "wait 2000\nquit\n", project_root, &diagnostics);
    defer script.deinit(gpa);
    var screen: Screen = .{ .inner = undefined, .gpa = gpa };
    try screen.inner.init(gpa, io, .{
        .title = "ymir test",
        .width = 400,
        .height = 300,
        .target = .offscreen,
        .density = 1,
    });
    defer screen.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root(project_root);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var runner: Runner = .{
        .gpa = gpa,
        .io = io,
        .out = &out.writer,
        .script = &script,
        .screen = &screen,
        .ctx = ctx,
        .app = &app,
        .arena_state = .init(gpa),
        .frame_arena = .init(gpa),
        .options = .{ .script = "wait.txt", .folder = project_root, .environ_map = &environ },
        .state_dir = null,
        .project_root = project_root,
        .github = .{ .mode = .{ .fixtures = .missing }, .origin = .{ .project = project_root } },
        .width = 400,
        .height = 300,
        .density = 1,
    };
    defer runner.github.deinit();
    defer runner.deinit();
    const index = try runner.scripted_add(SESSION_PREFIX ++ "1", false);
    try runner.open_session(index, .created);
    try runner.settle();

    SleepProbe.calls = 0;
    const before_ms = screen.now_ms();
    try runner.exec(script.entries.items(.command)[0]);
    const after_ms = screen.now_ms();
    try std.testing.expectEqual(0, SleepProbe.calls);
    try std.testing.expect(after_ms >= before_ms + 2000);
}

test "headless run: wait with a live terminal sleeps until closed" {
    // skip: PTY terminal runtime unsupported on this OS.
    if (!@import("TerminalRuntime.zig").supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var vtable: std.Io.VTable = undefined;
    const io = SleepProbe.init(&vtable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const project_root = root_buf[0..root_len];
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("HOME", project_root);

    var diagnostics: headless.Diagnostics = .{};
    var script = try headless.parse(gpa, io, "wait 48\nquit\n", project_root, &diagnostics);
    defer script.deinit(gpa);
    var screen: Screen = .{ .inner = undefined, .gpa = gpa };
    try screen.inner.init(gpa, io, .{
        .title = "ymir test",
        .width = 400,
        .height = 300,
        .target = .offscreen,
        .density = 1,
    });
    defer screen.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var app: App = .init(gpa);
    defer app.deinit();
    app.terminals.available = true;
    app.set_project_root(project_root);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var runner: Runner = .{
        .gpa = gpa,
        .io = io,
        .out = &out.writer,
        .script = &script,
        .screen = &screen,
        .ctx = ctx,
        .app = &app,
        .arena_state = .init(gpa),
        .frame_arena = .init(gpa),
        .options = .{ .script = "term.txt", .folder = project_root, .environ_map = &environ },
        .state_dir = null,
        .project_root = project_root,
        .github = .{ .mode = .{ .fixtures = .missing }, .origin = .{ .project = project_root } },
        .width = 400,
        .height = 300,
        .density = 1,
    };
    defer runner.github.deinit();
    defer runner.deinit();
    const index = try runner.scripted_add(SESSION_PREFIX ++ "1", false);
    try runner.open_session(index, .created);
    try runner.app.terminals.open();
    const tab_id = runner.app.terminals.selected.?;
    runner.app.terminals.active().?.grid = .{ .columns = 60, .rows = 12 };
    _ = try runner.step();
    try std.testing.expect(runner.terminals.running());

    SleepProbe.calls = 0;
    const before_ms = screen.now_ms();
    try runner.exec(.{ .wait_ms = 48 });
    try std.testing.expect(SleepProbe.calls > 0);
    try std.testing.expect(screen.now_ms() >= before_ms + 48);

    runner.app.terminals.close(gpa, tab_id);
    _ = try runner.step();
    try std.testing.expect(!runner.terminals.running());
    SleepProbe.calls = 0;
    const closed_before_ms = screen.now_ms();
    try runner.exec(.{ .wait_ms = 64 });
    try std.testing.expectEqual(0, SleepProbe.calls);
    try std.testing.expect(screen.now_ms() >= closed_before_ms + 64);
}

test "headless run: two runs of a spinner script emit identical shot bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const project_root = root_buf[0..root_len];
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("HOME", project_root);

    const shot_path = try std.fs.path.join(gpa, &.{ project_root, "spinner.png" });
    defer gpa.free(shot_path);
    const script_path = try std.fs.path.join(gpa, &.{ project_root, "spinner.txt" });
    defer gpa.free(script_path);
    const script_body = try std.fmt.allocPrint(
        gpa,
        "size 600 400\n" ++
            "wait \"Send a prompt to start\"\n" ++
            "agent {{\"type\":\"agent_start\"}}\n" ++
            "wait \"Working for\"\n" ++
            "shot \"{s}\"\n" ++
            "quit\n",
        .{shot_path},
    );
    defer gpa.free(script_body);
    try tmp.dir.writeFile(io, .{ .sub_path = "spinner.txt", .data = script_body });

    var out1: std.Io.Writer.Allocating = .init(gpa);
    defer out1.deinit();
    var err1: std.Io.Writer.Allocating = .init(gpa);
    defer err1.deinit();
    const code1 = try run(gpa, io, &out1.writer, &err1.writer, .{
        .script = script_path,
        .folder = project_root,
        .environ_map = &environ,
    });
    try std.testing.expectEqual(0, code1);
    const first = try tmp.dir.readFileAlloc(io, "spinner.png", gpa, .limited(4 << 20));
    defer gpa.free(first);
    try std.testing.expect(first.len > 0);

    // Shift the real clock so a real-clock runner draws a different animation phase.
    var out2: std.Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    var err2: std.Io.Writer.Allocating = .init(gpa);
    defer err2.deinit();
    const code2 = try run(gpa, io, &out2.writer, &err2.writer, .{
        .script = script_path,
        .folder = project_root,
        .environ_map = &environ,
        .real_clock_offset_ms = 250,
    });
    try std.testing.expectEqual(0, code2);
    const second = try tmp.dir.readFileAlloc(io, "spinner.png", gpa, .limited(4 << 20));
    defer gpa.free(second);
    try std.testing.expectEqualSlices(u8, first, second);
}

test "headless run: btw forks side session, keeps mode, isolates queue" {
    const gpa = std.testing.allocator;
    var vtable: std.Io.VTable = undefined;
    const io = SleepProbe.init(&vtable);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const project_root = root_buf[0..root_len];
    var environ: std.process.Environ.Map = .init(gpa);
    defer environ.deinit();
    try environ.put("HOME", project_root);

    var diagnostics: headless.Diagnostics = .{};
    var script = try headless.parse(gpa, io, "quit\n", project_root, &diagnostics);
    defer script.deinit(gpa);
    var screen: Screen = .{ .inner = undefined, .gpa = gpa };
    try screen.inner.init(gpa, io, .{
        .title = "ymir test",
        .width = 600,
        .height = 400,
        .target = .offscreen,
        .density = 1,
    });
    defer screen.deinit();
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root(project_root);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var runner: Runner = .{
        .gpa = gpa,
        .io = io,
        .out = &out.writer,
        .script = &script,
        .screen = &screen,
        .ctx = ctx,
        .app = &app,
        .arena_state = .init(gpa),
        .frame_arena = .init(gpa),
        .options = .{ .script = "btw.txt", .folder = project_root, .environ_map = &environ },
        .state_dir = null,
        .project_root = project_root,
        .github = .{ .mode = .{ .fixtures = .missing }, .origin = .{ .project = project_root } },
        .width = 600,
        .height = 400,
        .density = 1,
    };
    defer runner.github.deinit();
    defer runner.deinit();

    const main_idx = try runner.scripted_add("main", true);
    try runner.open_session(main_idx, .existing);
    try runner.setting_update(main_idx, .session, "mode", "full");
    try ymir_app.queue_link.enqueue_text(&app, "main", "main row", .queue);
    try std.testing.expectEqual(1, app.local_queue().?.count);
    try std.testing.expectEqualStrings(
        "full",
        app.status.value_name(ymir_app.status.MODE_SETTING).?,
    );

    // Opening /btw forks a b_ side session out of the session list, with parent's mode & no queue.
    app.intent = .{ .btw = .side };
    try runner.perform();
    const side = try gpa.dupe(u8, app.current().?);
    defer gpa.free(side);
    try std.testing.expect(std.mem.startsWith(u8, side, "b_"));
    try std.testing.expect(app.btw_active());
    try std.testing.expectEqual(1, app.session_count());
    try std.testing.expectEqualStrings(
        "full",
        app.status.value_name(ymir_app.status.MODE_SETTING).?,
    );
    try std.testing.expect(app.local_queue() == null or app.local_queue().?.count == 0);

    // Lowering Main lowers the open /btw; raising Main leaves /btw in Ask.
    app.intent = .btw_leave;
    try runner.perform();
    try std.testing.expectEqualStrings("main", app.current().?);
    try std.testing.expectEqual(1, app.local_queue().?.count);
    app.intent = .{ .write_setting = .{ .setting = .{
        .setting = ymir_app.status.MODE_SETTING,
        .value = @backingInt(ymir_app.status.Mode.ask),
    } } };
    try runner.perform();
    app.intent = .{ .btw = .side };
    try runner.perform();
    try std.testing.expectEqualStrings(side, app.current().?);
    try std.testing.expectEqualStrings(
        "ask",
        app.status.value_name(ymir_app.status.MODE_SETTING).?,
    );
    app.intent = .btw_leave;
    try runner.perform();
    app.intent = .{ .write_setting = .{ .setting = .{
        .setting = ymir_app.status.MODE_SETTING,
        .value = @backingInt(ymir_app.status.Mode.full),
    } } };
    try runner.perform();
    app.intent = .{ .btw = .side };
    try runner.perform();
    try std.testing.expectEqualStrings(
        "ask",
        app.status.value_name(ymir_app.status.MODE_SETTING).?,
    );

    // "/btw question" from Main switches to /btw, sends question, and leaves Main's composer empty.
    app.intent = .btw_leave;
    try runner.perform();
    app.composer.set_text("/btw is it tested?");
    app.intent = .{ .submit = .queue };
    try runner.perform();
    try std.testing.expectEqualStrings(side, app.current().?);
    try std.testing.expectEqualStrings("", app.composer.text());
    try std.testing.expect(runner.sent.len > 0);
    try std.testing.expectEqualStrings("is it tested?", app.btw.asked_of("main"));
    app.intent = .btw_leave;
    try runner.perform();
    try std.testing.expectEqualStrings("", app.composer.text());

    // A send of the user moves the view to the end, as with a real host.
    app.view.follow_requested = false;
    app.composer.set_text("own prompt");
    app.intent = .{ .submit = .queue };
    try runner.perform();
    try std.testing.expectEqualStrings("", app.composer.text());
    try std.testing.expect(app.view.follow_requested);
    app.view.follow_requested = false;
    try app.direct_prompt.appendSlice(gpa, "direct prompt");
    app.intent = .send_prompt;
    try runner.perform();
    try std.testing.expect(app.view.follow_requested);
}
