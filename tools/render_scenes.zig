//! `zig build render_scenes -Dui=gui -- --out DIR`: renders the Titan story scenes
//! (ui/ymui/titan/testing/story.zig) with no window: each button case (variant x size x state)
//! and the button, overlay and shell stories, in the dark and light modes at scale 1 and 2.
//! The frames come from the Titan test harness and are painted by the GUI painter on the CPU
//! canvas (ui/gui/soft_canvas.zig), so two runs on one OS give equal bytes.
//!
//! It writes `<out>/<os>/<scene>@<scale>x-<theme>-<mode>.png` and `<out>/<os>/manifest.json`
//! (tools/scene_manifest.zig); tools/compare_scenes.zig compares two such folders.

const std = @import("std");
const builtin = @import("builtin");
const gui = @import("gui");
const titan = @import("titan");
const ymui = @import("ymui");
const scene_manifest = @import("scene_manifest.zig");

/// The debug log of each handled input would bury the one summary line.
pub const std_options: std.Options = .{ .log_level = .info };

const story = titan.testing.story;
const Ui = titan.ui;
const Size = ymui.metrics.Size;
const Rgba = ymui.command.Rgba;

const THEME_NAME = "default";
const SCALES = [_]u32{ 1, 2 };
const MODES = [_]scene_manifest.Mode{ .dark, .light };
const GIT_FILE_BYTES_MAX = 1 << 20;
const BUTTON_CASES = story.matrix(Ui.DesignSpec.ButtonVariant, &story.story_states);
const ButtonCase = @TypeOf(BUTTON_CASES[0]);

const Scene = union(enum) {
    button_case: ButtonCase,
    button_grid,
    overlay,
    shell,

    fn size(scene: Scene) Size {
        return switch (scene) {
            .button_case => .{ .width = 200, .height = 64 },
            .button_grid => .{ .width = 640, .height = 360 },
            .overlay => .{ .width = 640, .height = 400 },
            .shell => .{ .width = 800, .height = 500 },
        };
    }

    fn name(scene: Scene, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        return switch (scene) {
            .button_case => |case| std.fmt.allocPrint(arena, "button-{t}-{t}-{s}", .{
                case.variant,
                case.size,
                state_name(case.state),
            }),
            .button_grid => "button-grid",
            .overlay => "overlay",
            .shell => "shell",
        };
    }
};

/// The one axis a story state turns on (story.story_states), or `rest`.
fn state_name(state: @FieldType(ButtonCase, "state")) []const u8 {
    if (state.hovered) return "hovered";
    if (state.active) return "active";
    if (state.focus_visible) return "focus_visible";
    if (state.selected) return "selected";
    if (state.disabled) return "disabled";
    if (state.loading) return "loading";
    return "rest";
}

const Renderer = struct {
    gpa: std.mem.Allocator,
    fonts: *const gui.font.Fonts,
    atlas: *gui.font.Atlas,
    theme: *const Ui.Theme,
    runtime: *titan.core.Runtime,
    scale: u32,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3 or !std.mem.eql(u8, args[1], "--out")) {
        std.debug.print("usage: render_scenes --out DIR\n", .{});
        return 2;
    }
    const start: std.Io.Timestamp = .now(io, .awake);
    const os_dir = try std.fs.path.join(arena, &.{ args[2], @tagName(builtin.os.tag) });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, os_dir);

    var scenes: std.ArrayList(Scene) = .empty;
    try scenes.ensureTotalCapacity(arena, BUTTON_CASES.len + 3);
    for (BUTTON_CASES) |case| scenes.appendAssumeCapacity(.{ .button_case = case });
    scenes.appendSliceAssumeCapacity(&.{ .button_grid, .overlay, .shell });

    var fonts: gui.font.Fonts = try .init();
    defer fonts.deinit();
    var atlas: gui.font.Atlas = try .init(gpa);
    defer atlas.deinit(gpa);

    var images: std.ArrayList(scene_manifest.Image) = .empty;
    const image_count = scenes.items.len * MODES.len * SCALES.len;
    std.debug.assert(image_count <= scene_manifest.IMAGES_MAX);
    try images.ensureTotalCapacity(arena, image_count);
    for (MODES) |mode| {
        const theme = try Ui.Theme.compile(&.{}, .{ .mode = switch (mode) {
            .dark => .dark,
            .light => .light,
        } });
        for (SCALES) |scale| {
            for (scenes.items) |scene| {
                var runtime: titan.core.Runtime = try .init(gpa, .{});
                defer runtime.deinit(gpa);
                const renderer: Renderer = .{
                    .gpa = gpa,
                    .fonts = &fonts,
                    .atlas = &atlas,
                    .theme = &theme,
                    .runtime = &runtime,
                    .scale = scale,
                };
                var canvas = try render(&renderer, scene);
                defer canvas.deinit(gpa);
                var bytes: std.Io.Writer.Allocating = .init(gpa);
                defer bytes.deinit();
                try gui.png.encode(gpa, canvas.picture, &bytes.writer);
                const scene_name = try scene.name(arena);
                const file = try std.fmt.allocPrint(arena, "{s}@{d}x-{s}-{t}.png", .{
                    scene_name,
                    scale,
                    THEME_NAME,
                    mode,
                });
                const path = try std.fs.path.join(arena, &.{ os_dir, file });
                try cwd.writeFile(io, .{ .sub_path = path, .data = bytes.written() });
                images.appendAssumeCapacity(.{
                    .file = file,
                    .scene = scene_name,
                    .theme = THEME_NAME,
                    .mode = mode,
                    .scale = scale,
                    .width = canvas.picture.width,
                    .height = canvas.picture.height,
                    .sha256 = try arena.dupe(u8, &scene_manifest.sha256_hex(bytes.written())),
                });
            }
        }
    }
    const manifest: scene_manifest.Manifest = .{
        .schema_version = scene_manifest.SCHEMA_VERSION,
        .os = builtin.os.tag,
        .arch = builtin.cpu.arch,
        .renderer_backend = .software,
        .git_commit = git_head(arena, io) catch "unknown",
        .images = images.items,
    };
    var json: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(manifest, .{ .whitespace = .indent_2 }, &json.writer);
    try json.writer.writeByte('\n');
    const manifest_path = try std.fs.path.join(arena, &.{ os_dir, scene_manifest.FILE_NAME });
    try cwd.writeFile(io, .{ .sub_path = manifest_path, .data = json.written() });
    const elapsed_ms = @divFloor(start.untilNow(io, .awake).toMicroseconds(), std.time.us_per_ms);
    std.debug.print("render_scenes: {d} images in {s} ({d} ms)\n", .{
        images.items.len,
        os_dir,
        elapsed_ms,
    });
    return 0;
}

fn render(renderer: *const Renderer, scene: Scene) !gui.SoftCanvas {
    switch (scene) {
        .button_case => |case| {
            const Case = story.ButtonCaseStory(Ui);
            var app: Case = .{ .runtime = renderer.runtime, .theme = renderer.theme, .case = case };
            return render_story(Case, &app, renderer, scene.size(), case);
        },
        .button_grid => {
            const Grid = story.ButtonStory(Ui);
            var app: Grid = .{ .runtime = renderer.runtime, .theme = renderer.theme };
            return render_story(Grid, &app, renderer, scene.size(), null);
        },
        .overlay => {
            const Overlay = story.OverlayStory(Ui);
            var app: Overlay = .{ .runtime = renderer.runtime, .theme = renderer.theme };
            return render_story(Overlay, &app, renderer, scene.size(), null);
        },
        .shell => {
            const Shell = story.ShellStory(Ui);
            var app: Shell = try .init(renderer.runtime, renderer.theme);
            return render_story(Shell, &app, renderer, scene.size(), null);
        },
    }
}

/// Settles the story, drives the input of the interaction state of `case` (hover, press or
/// keyboard focus on its button), then paints one frame at the renderer's scale.
fn render_story(
    comptime App: type,
    app: *App,
    renderer: *const Renderer,
    size: Size,
    case: ?ButtonCase,
) !gui.SoftCanvas {
    const gpa = renderer.gpa;
    var h: titan.testing.TestHarness(App) = try .init(gpa, .{ .metrics = .pixels(size, 1) });
    defer h.deinit();
    _ = try h.settle(app);
    if (case) |button| {
        const query: titan.testing.Query = .by_role(.button, @tagName(button.variant));
        const center = (try h.find(query, null)).center();
        if (button.state.hovered) {
            _ = try h.settle_with(app, &.{.{ .pointer_move = .{ .position = center } }});
        } else if (button.state.active) {
            _ = try h.settle_with(app, &.{
                .{ .pointer_move = .{ .position = center } },
                .{ .pointer_press = .{ .position = center } },
            });
        } else if (button.state.focus_visible) {
            _ = try h.settle_with(app, &.{.{ .key = .{ .code = .tab } }});
        }
    }
    const frame = try h.frame(app);
    const background = renderer.theme.core.color(.canvas);
    var canvas: gui.SoftCanvas = try .init(
        gpa,
        @intFromFloat(size.width * @as(f32, @floatFromInt(renderer.scale))),
        @intFromFloat(size.height * @as(f32, @floatFromInt(renderer.scale))),
        renderer.atlas,
        background,
    );
    errdefer canvas.deinit(gpa);
    try gui.paint.paint(&frame, &canvas, .{ .fonts = renderer.fonts, .atlas = renderer.atlas }, .{
        .logical = size,
        .density = @floatFromInt(renderer.scale),
    }, frame.caret_color);
    return canvas;
}

/// The commit of HEAD from the files of `.git` (a folder, or a worktree's `gitdir:` file).
fn git_head(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(GIT_FILE_BYTES_MAX);
    var git_dir: []const u8 = ".git";
    if (cwd.readFileAlloc(io, ".git", arena, limit)) |dot_git| {
        const prefix = "gitdir: ";
        if (!std.mem.startsWith(u8, dot_git, prefix)) return error.UnknownGitFile;
        git_dir = std.mem.trim(u8, dot_git[prefix.len..], " \r\n");
    } else |err| switch (err) {
        error.IsDir => {},
        else => |rest| return rest,
    }
    const head_path = try std.fs.path.join(arena, &.{ git_dir, "HEAD" });
    const head = std.mem.trim(u8, try cwd.readFileAlloc(io, head_path, arena, limit), " \r\n");
    const ref_prefix = "ref: ";
    if (!std.mem.startsWith(u8, head, ref_prefix)) return head;
    const ref = head[ref_prefix.len..];
    var common_dir = git_dir;
    const common_path = try std.fs.path.join(arena, &.{ git_dir, "commondir" });
    if (cwd.readFileAlloc(io, common_path, arena, limit)) |common| {
        const relative = std.mem.trim(u8, common, " \r\n");
        common_dir = try std.fs.path.resolve(arena, &.{ git_dir, relative });
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |rest| return rest,
    }
    for ([_][]const u8{ git_dir, common_dir }) |dir| {
        const ref_path = try std.fs.path.join(arena, &.{ dir, ref });
        const loose = cwd.readFileAlloc(io, ref_path, arena, limit) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |rest| return rest,
        };
        return std.mem.trim(u8, loose, " \r\n");
    }
    const packed_path = try std.fs.path.join(arena, &.{ common_dir, "packed-refs" });
    const packed_refs = try cwd.readFileAlloc(io, packed_path, arena, limit);
    var lines = std.mem.tokenizeScalar(u8, packed_refs, '\n');
    while (lines.next()) |line| {
        const hash, const ref_name = std.mem.cutScalar(u8, line, ' ') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, ref_name, " \r"), ref)) return hash;
    }
    return error.RefMissing;
}
